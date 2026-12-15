module Bot
  module Callbacks
    class ParticipationHandler < Bot::CallbackHandler
      protected
      
      def handle_participation(should_join)
        event = get_event
        return unless event
        
        result = Events::ChangeParticipation.call(event: event, actor: @user, join: should_join)
        if result.failure?
          AppLogger.error(
            'Bot::Callbacks::ParticipationHandler',
            'Failed to change participation',
            event_id: event.id,
            user_id: @user&.id,
            error_code: result.error_code,
            exception: result.error
          )
          answer_callback_query(I18n.t('invalid_input'), show_alert: true)
          return
        end

        changed = result.metadata[:changed]
        refresh_participation(event, changed)
        message_key = should_join ? 'event_joined' : 'event_unjoined'
        answer_callback_query(changed ? I18n.t(message_key) : nil)
      end

      def refresh_participation(event, changed)
        original_post = public_channel_chat? && event.channel_message_id == @message_id
        channel = original_post ? @chat_id : APP_CONFIG.public_channel_id
        Bot::Helpers::Notifier.new(@bot).refresh_channel_event(event, channel_id: channel)
        return if original_post

        update_event_message(event) if changed || stale_private_keyboard?(event)
      rescue => e
        AppLogger.error('Bot::Callbacks::ParticipationHandler', 'Failed to refresh participation card',
                        event_id: event.id, exception: e)
      end

      def stale_private_keyboard?(event)
        return false unless @chat.type == 'private'

        buttons = @message.message.reply_markup&.inline_keyboard
        return false unless buttons

        expected = participation_keyboard(event).inline_keyboard
        buttons.flatten.map(&:callback_data) != expected.flatten.map(&:callback_data)
      end
    end
  end
end
