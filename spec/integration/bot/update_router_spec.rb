require 'integration_helper'
require_relative '../../../app/bot/update_router'

RSpec.describe Bot::UpdateRouter do
  let(:bot_and_api) { recording_bot }
  let(:bot) { bot_and_api.first }
  let(:api) { bot_and_api.last }
  let(:router) { described_class.new(bot) }
  let(:user) { telegram_user(id: 101, first_name: 'Никита', username: 'nixon') }
  let(:private_chat) { telegram_chat(id: 101) }

  it 'reads a returning user once without trying to recreate the profile' do
    use_app_config('ADMIN_IDS' => [])
    router.call(telegram_message(from: user, chat: private_chat, text: '/start'))

    %w[/help /menu /start /scheduler_status /unsubscribe].each do |command|
      sql = capture_sql { router.call(telegram_message(from: user, chat: private_chat, text: command)) }
      expect(sql.grep(/"users"/)).to contain_exactly(/\ASELECT /)
    end

    expect(api.sent_messages.map { |payload| payload[:text] }).to eq(
      %w[start help menu start admin_only not_subscribed].map { |key| I18n.t(key) }
    )
  end

  it 'keeps the subscription and event ownership when a user changes name and removes their handle' do
    router.call(telegram_message(from: user, chat: private_chat, text: '/subscribe'))
    author = User.find_by!(telegram_id: user.id.to_s)
    expect(author.nickname).to eq('nixon')
    event = create_event(author: author, date: AppClock.today + 1)
    renamed = telegram_user(id: user.id, first_name: 'Николай')

    router.call(telegram_message(from: renamed, chat: private_chat, text: '/help'))

    expect(author.reload).to have_attributes(username: 'Николай', nickname: nil, subscribed_to_notifications: true)
    expect(event.reload.author.display_name).to eq('Николай')
    router.call(telegram_message(from: renamed, chat: private_chat, text: '/unsubscribe'))
    expect(author.reload).not_to be_subscribed_to_notifications
  end

  it 'loads authors and participants in bulk without mixing up event cards' do
    use_app_config('ADMIN_IDS' => [])
    viewer = create_user(telegram_id: user.id, username: user.first_name, nickname: user.username)
    Session.load(user.id.to_s)
    author = create_user(telegram_id: 202, username: 'Мария')
    guest = create_user(telegram_id: 303, username: 'Олег')
    events = Array.new(10) do |index|
      event = create_event(author: index.even? ? author : guest, date: AppClock.today + index + 1)
      event.participants << (index.even? ? viewer : author)
      event
    end
    message = telegram_message(from: user, chat: private_chat, text: 'Search')
    callback = telegram_callback(from: user, message: message, data: 'find_all')

    queries = capture_sql { router.call(callback) }

    cards = api.sent_messages.drop(1)
    expect(cards.size).to eq(events.size)
    cards.each_with_index do |card, index|
      action, organizer, rider = index.even? ? %w[unjoin Мария @nixon] : %w[join Олег Мария]
      expect(card[:text]).to include("Автор: #{organizer}", "Участники: #{rider}")
      expect(card[:reply_markup].inline_keyboard.flatten.map(&:callback_data))
        .to eq(["#{action}-#{events[index].id}"])
    end
    # Session and viewer, then events, authors, memberships and participants.
    expect(queries.grep(/\ASELECT /).size).to be <= 6
  end

  it 'skips database access for group conversations and command redirects' do
    chat = telegram_chat(id: -100_500, type: 'supergroup')
    sql = capture_sql do
      router.call(telegram_message(from: user, chat: chat, text: 'Привет'))
      router.call(telegram_message(from: user, chat: chat, text: '/create@TestVeloutroBot'))
    end

    expect(sql).to be_empty
    expect(api.sent_messages.size).to eq(1)
    expect(api.sent_messages.first[:reply_markup].inline_keyboard.dig(0, 0).url)
      .to eq('https://t.me/TestVeloutroBot?start=create')
  end

  it 'ignores group management buttons while the author is editing the event in private' do
    author = create_user(telegram_id: user.id)
    event = create_event(author: author, date: AppClock.today + 1, location: 'Сквер')
    private_card = telegram_message(from: user, chat: private_chat)
    router.call(telegram_callback(from: user, message: private_card, data: "edit_location-#{event.id}"))
    group_card = telegram_message(from: user, chat: telegram_chat(id: -100_500, type: 'supergroup'))

    sql = capture_sql do
      router.call(telegram_callback(from: user, message: group_card, data: "delete-#{event.id}", id: 'group'))
    end

    expect(sql).to be_empty
    expect(event.reload.location).to eq('Сквер')
    router.call(telegram_message(from: user, chat: private_chat, text: 'Набережная'))
    expect(event.reload.location).to eq('Набережная')
    expect(Session.find_by!(user_id: user.id.to_s)).to have_attributes(state: nil, edit_event_id: nil)
  end

  it 'routes a private subscribe command and keeps repeat delivery idempotent' do
    message = telegram_message(from: user, chat: private_chat, text: '/subscribe@TestVeloutroBot')

    router.call(message)
    sql = capture_sql { router.call(message) }

    expect(sql.grep(/"users"/)).to contain_exactly(/\ASELECT /)
    expect(User.find_by!(telegram_id: '101')).to be_subscribed_to_notifications
    expect(api.sent_messages.map { |payload| payload[:text] }).to eq(
      [I18n.t('subscribed_successfully'), I18n.t('already_subscribed')]
    )
  end

  it 'redirects a group command to the configured private bot chat' do
    group_chat = telegram_chat(id: -100_500, type: 'supergroup')
    message = telegram_message(from: user, chat: group_chat, text: '/create')

    router.call(message)

    payload = api.sent_messages.fetch(0)
    button = payload[:reply_markup].inline_keyboard.dig(0, 0)
    expect(payload[:chat_id]).to eq(group_chat.id)
    expect(button.url).to eq('https://t.me/TestVeloutroBot?start=create')
  end

  it 'uses the Telegram bot profile when no username is configured' do
    use_app_config('BOT_USERNAME' => nil)
    group_chat = telegram_chat(id: -100_501, type: 'supergroup')

    router.call(telegram_message(from: user, chat: group_chat, text: '/find'))

    expect(api.sent_messages).to contain_exactly(
      include(
        chat_id: group_chat.id,
        text: 'Для использования команд бота перейдите в личные сообщения с @TestVeloutroBot'
      )
    )
  end

  it 'uses the actual Telegram client response to redirect a group command without BOT_USERNAME' do
    use_app_config('BOT_USERNAME' => nil)
    group = telegram_chat(id: -100_500, type: 'supergroup')
    telegram = Telegram::Bot::Api.new('test-token', url: 'https://telegram.test')
    profile = { id: 123, is_bot: true, first_name: 'Велоутро', username: 'ExampleVeloBot' }
    get_me = stub_request(:post, 'https://telegram.test/bottest-token/getMe')
      .to_return(status: 200, body: { ok: true, result: profile }.to_json)
    sent = []
    stub_request(:post, 'https://telegram.test/bottest-token/sendMessage').to_return do |request|
      sent << URI.decode_www_form(request.body).to_h
      reply = { message_id: 12, date: 1_777_030_400, chat: group.to_h, text: 'Перейдите в личку' }
      { status: 200, body: { ok: true, result: reply }.to_json }
    end

    real_router = Bot::UpdateRouter.new(Struct.new(:api).new(telegram))
    real_router.call(telegram_message(from: user, chat: group, text: '/create'))

    expect(get_me).to have_been_requested.once
    expect(sent).to contain_exactly(include('chat_id' => group.id.to_s, 'text' => include('@ExampleVeloBot')))
  end

  it 'ignores a message without a sender' do
    message = Telegram::Bot::Types::Message.new(
      message_id: 11,
      date: 1_777_030_400,
      chat: private_chat,
      text: '/start'
    )

    expect do
      router.call(message)
    end.not_to change(Session, :count)

    expect(api.sent_messages).to be_empty
  end

  it 'returns the unknown-command message for private free text without state' do
    message = telegram_message(from: user, chat: private_chat, text: 'Привет')

    router.call(message)

    expect(api.sent_messages.last).to include(
      chat_id: private_chat.id,
      text: I18n.t('unknown_command')
    )
  end

  it 'routes a valid time through the persisted creation state' do
    session = Session.load(user.id.to_s)
    session.new_event = { 'date' => '2026-08-24' }
    session.state = 'choose_time'
    session.save!
    message = telegram_message(from: user, chat: private_chat, text: '09:30')

    router.call(message)

    session.reload
    expect(session.state).to eq('choose_type')
    expect(session.new_event['time']).to eq('09:30')
    expect(api.sent_messages.last[:text]).to eq(I18n.t('choose_type'))
  end

  it 'keeps the current state after invalid time input' do
    session = Session.load(user.id.to_s)
    session.new_event = { 'date' => '2026-08-24' }
    session.state = 'choose_time'
    session.save!
    message = telegram_message(from: user, chat: private_chat, text: '9:30')

    router.call(message)

    expect(session.reload.state).to eq('choose_time')
    expect(session.new_event['time']).to be_nil
    expect(api.sent_messages.last[:text]).to eq(I18n.t('invalid_input'))
  end

  it 'does not advance a text-entry state for a message without text' do
    session = Session.load(user.id.to_s)
    session.new_event = {
      'date' => '2026-08-24',
      'time' => '09:30',
      'type' => '🚴‍♀️ Велосипед'
    }
    session.state = 'choose_location'
    session.save!

    router.call(telegram_message(from: user, chat: private_chat))

    expect(session.reload.state).to eq('choose_location')
    expect(session.new_event).not_to have_key('location')
    expect(api.sent_messages.last).to include(
      chat_id: private_chat.id,
      text: I18n.t('invalid_input')
    )
  end

  it 'does not process a private creation state from a group message' do
    session = Session.load(user.id.to_s)
    session.new_event = { 'date' => '2026-08-24' }
    session.state = 'choose_time'
    session.save!
    group_chat = telegram_chat(id: -100_502, type: 'supergroup')

    router.call(telegram_message(from: user, chat: group_chat, text: '09:30'))

    expect(session.reload.state).to eq('choose_time')
    expect(session.new_event['time']).to be_nil
    expect(api.sent_messages).to be_empty

    router.call(telegram_message(from: user, chat: group_chat, text: '/start'))
    router.call(telegram_message(from: user, chat: private_chat, text: '10:15'))

    expect(session.reload.state).to eq('choose_type')
    expect(session.new_event['time']).to eq('10:15')
  end

  it 'stores a supported event type callback and advances the session' do
    session = Session.load(user.id.to_s)
    session.new_event = { 'date' => '2026-08-24', 'time' => '09:30' }
    session.state = 'choose_type'
    session['prompt_message_id'] = 10
    session.save!
    callback_message = telegram_message(from: user, chat: private_chat, text: 'Choose type')
    callback = telegram_callback(
      from: user,
      message: callback_message,
      data: '🚴‍♀️ Велосипед'
    )

    router.call(callback)

    session.reload
    expect(session.state).to eq('choose_location')
    expect(session.new_event['type']).to eq('🚴‍♀️ Велосипед')
    expect(api.sent_messages.last[:text]).to eq(I18n.t('choose_location'))
  end

  it 'finishes event creation from the persisted state without weather' do
    author = create_user(telegram_id: user.id, username: user.username)
    session = Session.load(user.id.to_s)
    session.new_event = {
      'author_id' => author.id,
      'date' => '2026-08-26',
      'time' => '09:30',
      'type' => '🚴‍♀️ Велосипед',
      'location' => 'Орёл'
    }
    session.state = 'enter_additional_info'
    session.save!
    message = telegram_message(from: user, chat: private_chat, text: '-')

    expect do
      router.call(message)
      router.call(message)
    end.to change(Event, :count).by(1)

    event = Event.order(:id).last
    expect(event).to have_attributes(
      author_id: author.id,
      event_type: '🚴‍♀️ Велосипед',
      additional_info: nil
    )
    expect(session.reload.state).to be_nil
    creation_message = api.sent_messages.first
    expect(creation_message[:text]).to eq(I18n.t('event_created'))
    expect(creation_message[:reply_markup].inline_keyboard.dig(0, 0).callback_data)
      .to eq("publish-#{event.id}")
    expect(api.sent_messages.last[:text]).to eq(I18n.t('unknown_command'))
  end

  it 'processes a channel join callback without creating a database session' do
    author = create_user(telegram_id: 202)
    event = create_event(author: author)
    channel = telegram_chat(id: -100_500, type: 'channel')
    sender = telegram_user(id: 202)
    callback_message = telegram_message(from: sender, chat: channel, text: 'Event', message_id: 55)
    callback = telegram_callback(from: user, message: callback_message, data: "join-#{event.id}")

    expect do
      router.call(callback)
    end.not_to change(Session, :count)

    participant = User.find_by!(telegram_id: user.id.to_s)
    expect(participant).to have_attributes(username: 'Никита', nickname: 'nixon')
    expect(event.participants.reload).to contain_exactly(participant)
    expect(api.callback_answers.last).to include(
      callback_query_id: callback.id,
      text: I18n.t('event_joined')
    )
    expect(api.edited_messages.last[:message_id]).to eq(55)
  end

  it 'answers a stale event callback instead of leaving the Telegram spinner active' do
    callback_message = telegram_message(from: user, chat: private_chat, text: 'Deleted event')
    callback = telegram_callback(from: user, message: callback_message, data: 'join-999999')

    router.call(callback)

    expect(api.callback_answers.last).to include(
      callback_query_id: callback.id,
      text: I18n.t('invalid_input'),
      show_alert: true
    )
  end

  private

  def capture_sql
    queries = []
    subscriber = lambda do |*args|
      payload = args.last
      queries << payload[:sql] unless payload[:cached] || payload[:name] == 'SCHEMA'
    end
    ActiveSupport::Notifications.subscribed(subscriber, 'sql.active_record') { yield }
    queries
  end
end
