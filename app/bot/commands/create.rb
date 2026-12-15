module Bot
  module Commands
    class Create < Bot::CommandHandler
      def execute
        return unless ensure_private_chat
        
        @session.new_event = { 'author_id' => @user.id }
        @session['creation_claim'] = nil
        send_calendar('choose_date', 'create')
      end
    end
  end
end
