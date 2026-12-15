module Bot
  module Callbacks
    class EditDate < Bot::CallbackHandler
      def process
        event = get_authorized_event
        return unless event

        message_text = Mustache.render(I18n.t('edit_date'), { event: event })
        send_html_message(message_text)
        send_calendar('edit_date', 'edit', event: event)

        answer_callback_query()
      end
    end
  end
end
