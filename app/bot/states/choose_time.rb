module Bot
  module States
    class ChooseTime < Bot::StateHandler
      def process
        time = @message.text
        
        unless EventTime.valid_input?(time)
          send_message(I18n.t('invalid_input'))
          return
        end
        
        save_event_attribute('time', time.strip)
        markup = create_keyboard(create_event_type_buttons)
        prompt = send_message(I18n.t('choose_type'), { reply_markup: markup })
        @session.save_prompt!('choose_type', prompt.message_id)
      end
    end
  end
end
