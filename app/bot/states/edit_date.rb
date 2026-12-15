module Bot
  module States
    class EditDate < Bot::StateHandler
      def process
        send_message(I18n.t('invalid_input'))
      end
    end
  end
end
