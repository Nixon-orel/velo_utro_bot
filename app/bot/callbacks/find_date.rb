module Bot
  module Callbacks
    class FindDate < Bot::CallbackHandler
      def process
        answer_callback_query

        send_calendar('find_events_on_date', 'find', text: I18n.t('calendar.select_date_for_search'))
      end
    end
  end
end
