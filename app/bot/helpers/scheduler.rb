require 'rufus-scheduler'

module Bot
  module Helpers
    class Scheduler
      LOCK_FILE_PATH = '/tmp/velo_utro_bot_scheduler.lock'
      LAST_MONTHLY_STATS_PATH = '/tmp/velo_utro_bot_last_monthly_stats'
      ANNOUNCEMENT_OUTBOX_POLL_INTERVAL = '30s'

      @scheduler = nil
      @daily_job = nil
      @monthly_job = nil
      @announcement_outbox_job = nil
      @daily_cron_expression = nil
      @mutex = Mutex.new
      @lock_file = nil
      @announcement_service = nil

      class << self
        def start(bot)
          return false unless enabled?

          @mutex.synchronize do
            return true if @scheduler&.up?

            unless acquire_lock
              log(:warn, 'Another scheduler instance holds the lock; startup skipped')
              return false
            end

            @scheduler = Rufus::Scheduler.new
            @announcement_service = build_announcement_service(bot)
            schedule_daily_announcement(bot) if APP_CONFIG.daily_announcement_enabled?
            schedule_monthly_statistics(bot) if APP_CONFIG.monthly_stats_day
            schedule_announcement_outbox_processing if announcement_outbox_needed?
          end

          process_announcement_outbox if @announcement_outbox_job
          log(:info, 'Schedulers started')
          true
        rescue => e
          log(:error, 'Failed to start schedulers', exception: e)
          stop
          false
        end

        def stop
          scheduler, lock_file = @mutex.synchronize do
            current_scheduler = @scheduler
            current_lock_file = @lock_file
            @scheduler = nil
            @daily_job = nil
            @monthly_job = nil
            @announcement_outbox_job = nil
            @daily_cron_expression = nil
            @lock_file = nil
            @announcement_service = nil
            [current_scheduler, current_lock_file]
          end

          begin
            scheduler.shutdown if scheduler&.up?
          ensure
            release_lock(lock_file)
          end
          log(:info, 'Scheduler stopped') if scheduler || lock_file
        end

        def status
          @mutex.synchronize do
            {
              scheduler_running: @scheduler&.up? || false,
              daily_job_active: !@daily_job.nil?,
              monthly_job_active: !@monthly_job.nil?,
              announcement_outbox_job_active: !@announcement_outbox_job.nil?,
              next_run: calculate_next_run(@daily_cron_expression),
              cron_expression: @daily_cron_expression,
              last_announcement_at: last_announcement_at,
              announcement_outbox_counts: Notifications::DailyAnnouncement.status_counts,
              jobs_count: @scheduler&.jobs&.count || 0,
              lock_held: lock_held?
            }
          end
        rescue => e
          log(:error, 'Failed to read scheduler status', exception: e)
          {
            scheduler_running: false,
            daily_job_active: false,
            monthly_job_active: false,
            announcement_outbox_job_active: false,
            next_run: nil,
            cron_expression: nil,
            last_announcement_at: nil,
            announcement_outbox_counts: { queued: 0, failed: 0 },
            jobs_count: 0,
            lock_held: false
          }
        end

        private

        def enabled?
          APP_CONFIG.daily_announcement_enabled? ||
            !APP_CONFIG.monthly_stats_day.nil? ||
            Notifications::DailyAnnouncement.backlog?
        end

        def schedule_daily_announcement(bot)
          hour, minute = APP_CONFIG.daily_announcement_time.split(':').map(&:to_i)
          @daily_cron_expression = "#{minute} #{hour} * * * UTC"
          @daily_job = @scheduler.schedule_cron(@daily_cron_expression) do
            send_daily_announcement(bot)
          end
          log(
            :info,
            'Daily announcement scheduled',
            configured_time: APP_CONFIG.daily_announcement_time,
            cron_expression: @daily_cron_expression
          )
        end

        def schedule_monthly_statistics(bot)
          stats_day = APP_CONFIG.monthly_stats_day
          cron_expression = "0 9 #{stats_day} * * UTC"
          @monthly_job = @scheduler.schedule_cron(cron_expression) { send_monthly_statistics(bot) }
          log(:info, 'Monthly statistics scheduled', day: stats_day, cron_expression: cron_expression)
        end

        def schedule_announcement_outbox_processing
          @announcement_outbox_job = @scheduler.every(ANNOUNCEMENT_OUTBOX_POLL_INTERVAL) do
            process_announcement_outbox
          end
        end

        def process_announcement_outbox
          @announcement_service&.process_pending
        rescue => e
          log(:error, 'Failed to process daily announcement outbox', exception: e)
          []
        end

        def announcement_outbox_needed?
          APP_CONFIG.daily_announcement_enabled? || Notifications::DailyAnnouncement.backlog?
        end

        def acquire_lock
          @lock_file = File.open(LOCK_FILE_PATH, File::RDWR | File::CREAT, 0o644)
          unless @lock_file.flock(File::LOCK_EX | File::LOCK_NB)
            @lock_file.close
            @lock_file = nil
            return false
          end

          @lock_file.rewind
          @lock_file.truncate(0)
          @lock_file.write(Process.pid.to_s)
          @lock_file.flush
          true
        rescue => e
          log(:error, 'Failed to acquire scheduler lock', exception: e)
          @lock_file&.close
          @lock_file = nil
          false
        end

        def release_lock(lock_file)
          return unless lock_file

          lock_file.flock(File::LOCK_UN)
          lock_file.close
          log(:info, 'Scheduler lock released')
        rescue => e
          log(:error, 'Failed to release scheduler lock', exception: e)
        end

        def lock_held?
          !@lock_file.nil? && !@lock_file.closed?
        end

        def send_daily_announcement(bot)
          unless lock_held?
            log(:warn, 'Scheduler lock disappeared; announcement aborted')
            return false
          end

          current_time = AppClock.utc_now
          if recent_announcement?(current_time)
            log(:info, 'Daily announcement skipped because the previous one was recent')
            return false
          end

          channel_id = APP_CONFIG.public_channel_id
          return false if channel_id.to_s.empty?

          events = Event.next_24_hours(now: AppClock.now).select(&:published?)
          delivered = announcement_service(bot).deliver(
            messages: announcement_messages(events),
            channel_id: channel_id,
            at: current_time
          )
          if delivered
            log(:info, 'Daily announcement sent', events_count: events.count)
          else
            log(:warn, 'Daily announcement queued for retry', events_count: events.count)
          end
          delivered
        rescue => e
          log(:error, 'Failed to send daily announcement', exception: e)
          false
        end

        def recent_announcement?(current_time)
          last_time = last_announcement_at
          last_time && current_time.to_i - last_time.to_i < 20.hours
        end

        def last_announcement_at
          Notifications::DailyAnnouncement.last_completed_at&.utc
        rescue ActiveRecord::ActiveRecordError => e
          log(:warn, 'Failed to read last announcement delivery', exception: e)
          nil
        end

        def announcement_messages(events)
          if events.empty?
            return [
              {
                key: 'empty',
                text: I18n.t('daily_announcement_no_events')
              }
            ]
          end

          Event.preload_card_data(events)
          [{ key: 'header', text: I18n.t('daily_announcement_header') }] +
            events.map do |event|
              {
                key: "event:#{event.id}",
                text: Bot::Helpers::Formatter.event_info(event)
              }
            end
        end

        def announcement_service(bot)
          @announcement_service ||= build_announcement_service(bot)
        end

        def build_announcement_service(bot)
          Notifications::DailyAnnouncement.new(
            gateway: Notifications::TelegramGateway.new(bot)
          )
        end

        def send_monthly_statistics(bot)
          previous_month = AppClock.today - 1.month
          stats_period = "#{previous_month.year}-#{previous_month.month}"
          return false if monthly_statistics_sent?(stats_period)

          statistics = Bot::Helpers::Statistics.new(bot)
          unless statistics.send_monthly_report
            log(:warn, 'Monthly statistics were not sent', period: stats_period)
            return false
          end

          File.write(LAST_MONTHLY_STATS_PATH, stats_period)
          log(:info, 'Monthly statistics sent', period: stats_period)
          true
        rescue => e
          log(:error, 'Failed to send monthly statistics', exception: e)
          false
        end

        def monthly_statistics_sent?(stats_period)
          return false unless File.exist?(LAST_MONTHLY_STATS_PATH)

          File.read(LAST_MONTHLY_STATS_PATH).strip == stats_period
        end

        def calculate_next_run(cron_expression)
          return nil unless cron_expression

          minute, hour = cron_expression.split(' ').first(2).map(&:to_i)
          now = AppClock.utc_now
          next_run = Time.utc(now.year, now.month, now.day, hour, minute)
          next_run <= now ? next_run + 1.day : next_run
        end

        def log(level, message, **context)
          AppLogger.public_send(level, 'Bot::Helpers::Scheduler', message, pid: Process.pid, **context)
        end
      end
    end
  end
end
