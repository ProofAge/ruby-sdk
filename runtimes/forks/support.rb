# frozen_string_literal: true

require_relative "../lib/harness"
require "proofage"
require "json"

# Shared by the fork scenarios. The client talks to the stand-in's TLS front, so the pooled
# connections are TLS sockets: closing an inherited one in a child would send a close_notify on the
# socket the parent still uses.
module ForkSupport
  module_function

  def client
    @client ||= ProofAge::Client.new
  end

  # The create call echoes its external_id: a stranger's answer on a shared socket shows at once.
  def echo(marker = unique_marker("fork"))
    got = client.verifications.create(external_id: marker).external_id
    [marker, got]
  end

  def warm!
    client.workspace.get
    client.verifications.get("0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b")
    # The pool drops a connection idle for longer than Net::HTTP's keep-alive timeout (2 s): lengthen
    # it, so "the same object" below means the parent's socket survived, not that it was never reused.
    idle_connections.each { |http| http.keep_alive_timeout = 600 }
    self
  end

  # The pool's idle connection objects (the default adapter's), for "the parent's connection
  # survived" checks.
  def idle_connections
    adapter = client.instance_variable_get(:@adapter)
    adapter.instance_variable_get(:@idle).map { |c| c.http }
  end

  # What a parent checks once its children are gone: its pooled sockets are the same objects as
  # before, still started, and a request on them gets its own answer.
  def parent_state(before_ids)
    GC.start
    sent, got = echo("parent")
    after = idle_connections
    {answer_ok: sent == got, same_connection: !(after.map(&:object_id) & before_ids).empty?, started: after.all?(&:started?), pid: Process.pid}
  end
end
