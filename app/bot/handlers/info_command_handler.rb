module Bot
  module Handlers
    class InfoCommandHandler < Bot::CommandHandler
      def execute
        return unless ensure_private_chat
        
        send_html_message(build_message)
      end
      
      private
      
      def build_message
        message = I18n.t(message_key)
        message += "\n" + I18n.t('admin_commands') if @user.admin?
        message
      end
      
      def message_key
        raise NotImplementedError, "#{self.class} должен определить message_key"
      end
    end
  end
end
