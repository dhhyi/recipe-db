require "spec"
require "http/client"
require "http/server"

private def with_server(mode : String?, &)
  # The application uses a fixed port; refuse to test against another listener.
  TCPServer.new("127.0.0.1", 8081).close
  process = Process.new(
    "#{__DIR__}/../target/link-extract",
    env: {"MODE" => mode, "DATA_LOCATION" => nil},
    output: Process::Redirect::Inherit,
    error: Process::Redirect::Inherit,
  )
  status = Channel(Process::Status).new(1)
  spawn { status.send(process.wait) }

  begin
    deadline = Time.instant + 5.seconds
    loop do
      select
      when result = status.receive
        fail "Link Extract exited before becoming healthy: #{result}"
      else
      end
      begin
        client = HTTP::Client.new("127.0.0.1", 8081)
        client.connect_timeout = 100.milliseconds
        client.read_timeout = 100.milliseconds
        break if client.get("/health").status_code == 200
      rescue IO::Error
      ensure
        client.try &.close
      end
      raise "Link Extract did not become healthy" if Time.instant >= deadline
      sleep 10.milliseconds
    end
    yield process, status
  ensure
    if Process.exists?(process.pid)
      process.signal(Signal::KILL)
      status.receive
    end
  end
end

private def stop_server(process, status)
  started = Time.instant
  process.signal(Signal::TERM)
  select
  when result = status.receive
    result.success?.should be_true
    result.exit_code.should eq(0)
    (Time.instant - started).should be < 5.seconds
  when timeout(5.seconds)
    fail "Link Extract did not exit within five seconds of SIGTERM"
  end
end

describe "SIGTERM shutdown" do
  [nil, "production", "testing", "backup"].each do |mode|
    it "exits cleanly while idle with MODE=#{mode.inspect}" do
      with_server(mode) do |process, status|
        stop_server(process, status)
      end
    end
  end

  it "cancels an in-flight website request and exits cleanly" do
    received = Channel(Nil).new(1)
    release = Channel(Nil).new
    fixture = HTTP::Server.new do |context|
      received.send(nil)
      release.receive?
      context.response.content_type = "text/html"
      context.response.print "<title>Delayed fixture</title>"
    end
    address = fixture.bind_unused_port("127.0.0.1")
    spawn { fixture.listen }

    begin
      with_server("testing") do |process, status|
        cancelled = Channel(Bool).new(1)
        spawn do
          begin
            HTTP::Client.get("http://127.0.0.1:8081/link-extract?url=http://#{address}/page")
            cancelled.send(false)
          rescue IO::Error
            cancelled.send(true)
          end
        end
        select
        when received.receive
        when timeout(5.seconds)
          fail "Link Extract did not request the fixture"
        end

        stop_server(process, status)
        select
        when result = cancelled.receive
          result.should be_true
        when timeout(1.second)
          fail "The in-flight extraction was not cancelled"
        end
      end
    ensure
      release.close
      fixture.close
    end
  end
end
