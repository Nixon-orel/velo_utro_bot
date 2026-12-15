require 'spec_helper'
require 'open3'
require 'rbconfig'

RSpec.describe 'application boot' do
  it 'loads the compatibility entrypoint without starting a runtime' do
    script = <<~RUBY
      runtime_guard = TracePoint.new(:call) do |call|
        if call.method_id == :run && defined?(Bot::Runner) && call.self.equal?(Bot::Runner)
          abort 'Bot::Runner.run called during import'
        end
        if call.method_id == :run! && defined?(App) && call.self.equal?(App)
          abort 'App.run! called during import'
        end
      end
      runtime_guard.enable { require './app' }
      abort 'App is not loaded' unless defined?(App)
      abort 'Bot::Runner is not loaded' unless defined?(Bot::Runner)
      puts 'entrypoint loaded'
    RUBY

    stdout, stderr, status = Open3.capture3(
      {
        'RACK_ENV' => 'test',
        'DB_NAME' => 'velo_utro_bot_test',
        'DB_HOST' => '127.0.0.1',
        'DB_PORT' => '55432',
        'DB_USER' => 'postgres',
        'DB_PASSWORD' => 'postgres',
        'TG_TOKEN' => ''
      },
      'timeout',
      '30s',
      RbConfig.ruby,
      '-e',
      script,
      chdir: VELO_UTRO_ROOT
    )

    expect(status).to be_success, "Entrypoint check failed (#{status}): #{stderr}"
    expect(stdout.lines.map(&:chomp)).to include('entrypoint loaded')
  end
end
