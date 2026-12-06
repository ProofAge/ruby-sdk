# frozen_string_literal: true

require_relative "support"

# Run in the master by a before_fork hook: the connection warmed at boot must still be the same
# object and answer correctly after earlier children came and went. Appends one JSON line.
module ParentProbe
  module_function

  # Starts a thread in the master that, every half second for as long as the master lives, checks
  # its warmed connection: the same object, started, answering with its own marker, whatever
  # children were forked, killed and reaped meanwhile. Appends one JSON line per probe.
  def watch!(path)
    @before ||= ForkSupport.idle_connections.map(&:object_id) # called after the warm-up, before the first fork
    @thread ||= Thread.new do
      loop do
        state = ForkSupport.parent_state(@before)
        File.open(path, "a") { |f| f.puts(JSON.generate(state)) }
        sleep 0.5
      end
    end
  end
end
