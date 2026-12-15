require 'integration_helper'
require_relative '../../../app/bot/update_router'

RSpec.describe 'Telegram callback flows' do
  let(:telegram_author) { telegram_user(id: 101, first_name: 'Никита', username: 'nixon') }
  let(:private_chat) { telegram_chat(id: 101) }
  let(:callback_message) do
    telegram_message(from: telegram_author, chat: private_chat, text: 'Event', message_id: 55)
  end

  before do
    use_app_config('PUBLIC_CHANNEL_ID' => '@veloutro', 'ADMIN_IDS' => [])
  end

  it 'publishes and notifies subscribers only once after a repeated callback' do
    bot, api = recording_bot
    router = Bot::UpdateRouter.new(bot)
    author = create_user(telegram_id: telegram_author.id)
    subscriber = create_user(telegram_id: 202, subscribed_to_notifications: true)
    event = create_event(author: author, published: false)
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "publish-#{event.id}"
    )

    router.call(callback)
    router.call(callback)

    expect(event.reload).to have_attributes(published: true, channel_message_id: 1)
    expect(api.sent_messages.map { |payload| payload[:chat_id] }).to eq(
      ['@veloutro', subscriber.telegram_id]
    )
    expect(api.callback_answers.map { |payload| payload[:text] }).to eq(
      [I18n.t('event_published'), 'Событие уже опубликовано']
    )
  end

  it 'keeps an event unpublished and reports a Telegram delivery failure' do
    bot, api = recording_bot(send_errors: [Faraday::TimeoutError.new('timeout')])
    author = create_user(telegram_id: telegram_author.id)
    event = create_event(author: author, published: false)
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "publish-#{event.id}"
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(event.reload).not_to be_published
    expect(api.sent_messages.map { |payload| payload[:chat_id] }).to eq(['@veloutro'])
    expect(api.callback_answers.last).to include(
      text: I18n.t('publish_error'),
      show_alert: true
    )
  end

  it 'rejects editing another author event without changing the session' do
    bot, api = recording_bot
    author = create_user(telegram_id: 202)
    event = create_event(author: author)
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "edit-#{event.id}"
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(Session.find_by!(user_id: telegram_author.id.to_s).state).to be_nil
    expect(api.sent_messages).to be_empty
    expect(api.callback_answers.last).to include(
      text: I18n.t('not_author'),
      show_alert: true
    )
  end

  it 'updates a private event message only for the first repeated join callback' do
    bot, api = recording_bot
    author = create_user(telegram_id: 202)
    event = create_event(author: author)
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "join-#{event.id}"
    )

    router = Bot::UpdateRouter.new(bot)
    router.call(callback)
    router.call(callback)

    participant = User.find_by!(telegram_id: telegram_author.id.to_s)
    expect(event.participants.reload).to contain_exactly(participant)
    expect(api.edited_messages.count).to eq(1)
    expect(api.edited_messages.first[:reply_markup].inline_keyboard.flatten.map(&:callback_data))
      .to eq(["unjoin-#{event.id}"])
    expect(api.callback_answers.first[:text]).to eq(I18n.t('event_joined'))
    expect(api.callback_answers.last).not_to have_key(:text)
  end

  [
    ['channel', '@veloutro', 'veloutro'],
    ['supergroup', '@VeloUtro', 'veloutro'],
    ['channel', '-100500', nil]
  ].each do |type, channel_id, username|
    it "keeps both buttons after joining and leaving in a #{type} configured as #{channel_id}" do
      use_app_config('PUBLIC_CHANNEL_ID' => channel_id)
      bot, api = recording_bot
      router = Bot::UpdateRouter.new(bot)
      author = create_user(telegram_id: 202)
      event = create_event(author: author, published: true, channel_message_id: 56)
      chat = Telegram::Bot::Types::Chat.new({ id: -100_500, type: type, username: username }.compact)
      message = telegram_message(from: telegram_user(id: 202), chat: chat, message_id: 56)

      %w[join unjoin].each do |action|
        callback = telegram_callback(from: telegram_author, message: message, data: "#{action}-#{event.id}")
        expect { router.call(callback) }.to change { api.edited_messages.size }.by(1)
        edit = api.edited_messages.last
        expect(edit).to include(chat_id: chat.id, message_id: 56)
        expect(edit[:reply_markup].inline_keyboard.flatten.map(&:callback_data))
          .to eq(["join-#{event.id}", "unjoin-#{event.id}"])
        expect(event.participants.reload.map(&:telegram_id)).to eq(action == 'join' ? ['101'] : [])
      end
    end
  end

  it 'does not use the channel keyboard in a private chat or another group' do
    bot, api = recording_bot
    router = Bot::UpdateRouter.new(bot)
    author = create_user(telegram_id: 202)
    event = create_event(author: author, published: true, channel_message_id: 56)
    chats = [
      Telegram::Bot::Types::Chat.new(id: 101, type: 'private', username: 'veloutro'),
      Telegram::Bot::Types::Chat.new(id: -100_501, type: 'supergroup', username: 'another_group')
    ]

    chats.each do |chat|
      message = telegram_message(from: telegram_author, chat: chat, message_id: 56)
      %w[join unjoin].each do |action|
        callback = telegram_callback(from: telegram_author, message: message, data: "#{action}-#{event.id}")
        router.call(callback)
        expected = action == 'join' ? "unjoin-#{event.id}" : "join-#{event.id}"
        expect(api.edited_messages.last[:reply_markup].inline_keyboard.flatten.map(&:callback_data))
          .to eq([expected])
      end
    end
  end

  it 'keeps one shared signup list on the original group post after a location change' do
    bot, api = recording_bot
    router = Bot::UpdateRouter.new(bot)
    author = create_user(telegram_id: telegram_author.id)
    event = create_event(author: author, date: AppClock.today + 1, location: 'Сквер', published: false)
    router.call(telegram_callback(from: telegram_author, message: callback_message, data: "publish-#{event.id}"))
    expect(api.sent_messages.first).to include(chat_id: '@veloutro', text: include('Сквер'))
    post_id = event.reload.channel_message_id
    expect(post_id).not_to be_nil

    router.call(telegram_callback(from: telegram_author, message: callback_message,
                                  data: "edit_location-#{event.id}", id: 'edit'))
    router.call(telegram_message(from: telegram_author, chat: private_chat, text: 'Парк Победы'))

    expect(event.reload).to have_attributes(channel_message_id: post_id, location: 'Парк Победы')
    post = api.edited_messages.last
    expect(post).to include(chat_id: '@veloutro', message_id: post_id, text: include('Парк Победы'))
    chat = Telegram::Bot::Types::Chat.new(id: -100_500, type: 'supergroup', username: 'veloutro')
    maria = telegram_user(id: 202, username: 'maria')
    ivan = telegram_user(id: 303, username: 'ivan')
    buttons = ["join-#{event.id}", "unjoin-#{event.id}"]
    expect(post[:reply_markup].inline_keyboard.flatten.map(&:callback_data)).to eq(buttons)

    changes = [
      [maria, 'join', %w[maria]],
      [ivan, 'join', %w[maria ivan]],
      [maria, 'unjoin', %w[ivan]]
    ]
    changes.each do |actor, action, guests|
      message = telegram_message(from: telegram_user(id: 999), chat: chat, message_id: post_id, text: post[:text])
      callback = telegram_callback(from: actor, message: message, data: "#{action}-#{event.id}",
                                   id: "#{actor.id}-#{action}")
      expect { router.call(callback) }.to change { api.edited_messages.size }.by(1)
      post = api.edited_messages.last
      expect(post).to include(chat_id: chat.id, message_id: post_id, text: include('Парк Победы'))
      expect(post[:reply_markup].inline_keyboard.flatten.map(&:callback_data)).to eq(buttons)
      riders = post[:text].lines.find { |line| line.include?('Участники:') }
      expect(riders.split('Участники: ').last.strip.split(', ')).to match_array(guests.map { |name| "@#{name}" })
      expect(event.participants.reload.map(&:nickname)).to match_array(guests)
    end
    expect(Session.where(user_id: %w[202 303])).to be_empty
  end

  it 'updates both the private card and the original public post on join and leave' do
    bot, api = recording_bot
    router = Bot::UpdateRouter.new(bot)
    event = create_event(author: create_user(telegram_id: 202), published: true, channel_message_id: 781)

    %w[join unjoin].each do |action|
      callback = telegram_callback(from: telegram_author, message: callback_message, data: "#{action}-#{event.id}", id: action)
      expect { router.call(callback) }.to change { api.edited_messages.size }.by(2)
      edits = api.edited_messages.last(2).index_by { |message| message[:chat_id] }
      private_edit = edits.fetch(private_chat.id)
      public_edit = edits.fetch('@veloutro')
      expect(private_edit[:message_id]).to eq(55)
      expect(public_edit[:message_id]).to eq(781)
      expect(public_edit[:reply_markup].inline_keyboard.flatten.map(&:callback_data))
        .to eq(["join-#{event.id}", "unjoin-#{event.id}"])
      next_action = action == 'join' ? 'unjoin' : 'join'
      expect(private_edit[:reply_markup].inline_keyboard.flatten.map(&:callback_data)).to eq(["#{next_action}-#{event.id}"])
      expect(public_edit[:text]).to eq(private_edit[:text])
      expect(public_edit[:text].include?('@nixon')).to eq(action == 'join')
    end
    expect(api.sent_messages).to be_empty
  end

  %w[join unjoin].each do |action|
    it "repairs a failed group edit on a repeated #{action} without repeating the membership change" do
      use_app_config('PUBLIC_CHANNEL_ID' => '-100500')
      bot, api = recording_bot(edit_errors: [Faraday::TimeoutError.new('offline')])
      router = Bot::UpdateRouter.new(bot)
      event = create_event(author: create_user(telegram_id: 202), published: true, channel_message_id: 781)
      event.participants << create_user(telegram_id: telegram_author.id) if action == 'unjoin'
      post = telegram_message(from: telegram_user(id: 999), chat: telegram_chat(id: -100_500, type: 'supergroup'),
                              message_id: 781)
      data = "#{action}-#{event.id}"
      router.call(telegram_callback(from: telegram_author, message: post, data: data, id: 'initial'))
      expect(event.participants.reload.map(&:telegram_id)).to eq(action == 'join' ? ['101'] : [])
      expect(api.edited_messages.size).to eq(1)

      expect do
        router.call(telegram_callback(from: telegram_author, message: post, data: data, id: 'retry'))
      end.not_to change { event.participants.reload.map(&:id) }

      expect(api.edited_messages.size).to eq(2)
      expect(api.edited_messages.last).to include(chat_id: -100_500, message_id: 781)
      expect(api.edited_messages.last[:text].include?('@nixon')).to eq(action == 'join')
      expect(api.callback_answers.map { |answer| answer[:callback_query_id] }).to eq(%w[initial retry])
      expect(api.sent_messages).to be_empty
    end
  end

  it 'repairs the original post when a private join is repeated after the public edit failed' do
    bot, api = recording_bot(edit_errors: [Faraday::TimeoutError.new('offline')])
    router = Bot::UpdateRouter.new(bot)
    event = create_event(author: create_user(telegram_id: 202), published: true, channel_message_id: 781)
    callback = telegram_callback(from: telegram_author, message: callback_message, data: "join-#{event.id}")
    router.call(callback)
    router.call(callback)

    expect(api.edited_messages.map { |m| m[:message_id] }).to eq([781, 55, 781])
    expect(api.edited_messages.last[:text]).to include('Участники: @nixon')
    expect(event.participants.reload.map(&:telegram_id)).to eq(['101'])
    expect(api.callback_answers.size).to eq(2)
  end

  it 'repairs a stale private button after Telegram updated only the public post' do
    bot, api = recording_bot(edit_errors: [nil, Faraday::TimeoutError.new('offline')])
    router = Bot::UpdateRouter.new(bot)
    event = create_event(author: create_user(telegram_id: 202), date: AppClock.today + 1,
                         published: true, channel_message_id: 781)
    router.call(telegram_callback(from: telegram_author, message: callback_message, data: 'find_all'))
    card = api.last_sent_message
    action = card.reply_markup.inline_keyboard.dig(0, 0).callback_data
    expect(action).to eq("join-#{event.id}")
    %w[initial retry].each do |id|
      router.call(telegram_callback(from: telegram_author, message: card, data: action, id: id))
    end
    edits = api.edited_messages.select { |message| message[:chat_id] == private_chat.id }
    expect(edits.size).to eq(2)
    expect(edits.last[:reply_markup].inline_keyboard.dig(0, 0).callback_data).to eq("unjoin-#{event.id}")
    expect(event.participants.reload.map(&:telegram_id)).to eq(['101'])
    expect(api.callback_answers.last).to eq(callback_query_id: 'retry')
  end

  %w[join unjoin].each do |action|
    it "repairs the original two-button subscriber card on a repeated #{action}" do
      bot, api = recording_bot(edit_errors: [nil, Faraday::TimeoutError.new('offline')])
      router = Bot::UpdateRouter.new(bot)
      event = create_event(author: create_user(telegram_id: telegram_author.id), published: false)
      subscriber = create_user(telegram_id: 202, nickname: 'guest', subscribed_to_notifications: true)
      event.participants << subscriber if action == 'unjoin'
      router.call(telegram_callback(from: telegram_author, message: callback_message, data: "publish-#{event.id}"))
      notification = api.sent_messages.find { |payload| payload[:chat_id] == subscriber.telegram_id }
      markup = notification.fetch(:reply_markup)
      expect(markup.inline_keyboard.flatten.map(&:callback_data)).to eq(["join-#{event.id}", "unjoin-#{event.id}"])
      guest = telegram_user(id: 202, username: 'guest')
      card = Telegram::Bot::Types::Message.new(message_id: 33, chat: telegram_chat(id: guest.id),
                                                date: 1_777_030_400, text: notification[:text], reply_markup: markup)
      %w[initial retry].each do |id|
        router.call(telegram_callback(from: guest, message: card, data: "#{action}-#{event.id}", id: id))
      end

      expect(event.participants.reload.map(&:id)).to eq(action == 'join' ? [subscriber.id] : [])
      edits = api.edited_messages.select { |message| message[:chat_id] == guest.id }
      expect(edits.length).to eq(2)
      expected = action == 'join' ? 'unjoin' : 'join'
      expect(edits.last[:reply_markup].inline_keyboard.flatten.map(&:callback_data)).to eq(["#{expected}-#{event.id}"])
      expect(edits.last[:text].include?('@guest')).to eq(action == 'join')
      expect(api.callback_answers.last).to eq(callback_query_id: 'retry')
    end
  end

  it 'removes a participant through a channel callback' do
    bot, api = recording_bot
    author = create_user(telegram_id: 202)
    participant = create_user(telegram_id: telegram_author.id)
    event = create_event(author: author)
    event.participants << participant
    channel = telegram_chat(id: -100_500, type: 'channel')
    channel_message = telegram_message(from: telegram_author, chat: channel, text: 'Event', message_id: 56)
    callback = telegram_callback(
      from: telegram_author,
      message: channel_message,
      data: "unjoin-#{event.id}"
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(event.participants.reload).to be_empty
    expect(api.edited_messages.last).to include(chat_id: channel.id, message_id: 56)
    expect(api.callback_answers.last[:text]).to eq(I18n.t('event_unjoined'))
  end

  it 'finishes deletion after one participant notification fails' do
    bot, api = recording_bot(send_errors: [Faraday::TimeoutError.new('timeout')])
    author = create_user(telegram_id: telegram_author.id)
    participant = create_user(telegram_id: 202)
    event = create_event(author: author, published: false)
    event.participants << participant
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "delete-#{event.id}"
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(Event.exists?(event.id)).to be(false)
    expect(api.sent_messages.map { |payload| payload[:chat_id] }).to eq([participant.telegram_id])
    expect(api.deleted_messages.last).to include(chat_id: private_chat.id, message_id: 55)
    expect(api.callback_answers.last[:text]).to eq(I18n.t('event_deleted'))
  end

  it 'does not let another user delete an event' do
    bot, api = recording_bot
    author = create_user(telegram_id: 202)
    event = create_event(author: author)
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "delete-#{event.id}"
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(Event.exists?(event.id)).to be(true)
    expect(api.sent_messages).to be_empty
    expect(api.deleted_messages).to be_empty
    expect(api.callback_answers.last).to include(
      text: I18n.t('not_author'),
      show_alert: true
    )
  end

  it 'notifies the channel and participants when a future published event is deleted' do
    AppClock.source = -> { Time.zone.local(2026, 8, 24, 12, 0) }
    bot, api = recording_bot
    author = create_user(telegram_id: telegram_author.id)
    participant = create_user(telegram_id: 202)
    event = create_event(
      author: author,
      date: Date.new(2026, 8, 25),
      published: true,
      channel_message_id: 77
    )
    event.participants << participant
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "delete-#{event.id}"
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(Event.exists?(event.id)).to be(false)
    expect(api.sent_messages.map { |payload| payload[:chat_id] }).to eq(
      ['@veloutro', participant.telegram_id]
    )
    expect(api.sent_messages.first[:text]).to include(
      'Мероприятие отменено',
      'было отменено организатором'
    )
    expect(api.callback_answers.last[:text]).to eq(I18n.t('event_deleted'))
  end

  it 'does not announce deletion of an already started published event' do
    AppClock.source = -> { Time.zone.local(2026, 8, 24, 12, 0) }
    bot, api = recording_bot
    author = create_user(telegram_id: telegram_author.id)
    event = create_event(
      author: author,
      date: Date.new(2026, 8, 24),
      time: '11:59',
      published: true,
      channel_message_id: 77
    )
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: "delete-#{event.id}"
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(Event.exists?(event.id)).to be(false)
    expect(api.sent_messages).to be_empty
    expect(api.callback_answers.last[:text]).to eq(I18n.t('event_deleted'))
  end

  it 'answers an unknown callback instead of leaving it pending' do
    bot, api = recording_bot
    callback = telegram_callback(
      from: telegram_author,
      message: callback_message,
      data: 'unsupported-action'
    )

    Bot::UpdateRouter.new(bot).call(callback)

    expect(api.callback_answers.last).to include(
      text: I18n.t('unknown_command'),
      show_alert: true
    )
  end
end
