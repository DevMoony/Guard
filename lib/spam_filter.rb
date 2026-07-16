# frozen_string_literal: true

module ModBot
  # In-memory sliding-window spam detector. Keyed by [guild_id, user_id],
  # each entry holds recent message timestamps; if a user crosses the
  # configured threshold within the interval, `flag!` returns true once
  # and resets the window so the same burst doesn't re-trigger repeatedly.
  #
  # Also tracks duplicate-content spam (same message repeated) and
  # mention-flooding (mass @mentions in one message), which raw
  # rate-limiting alone won't catch.
  class SpamFilter
    Window = Struct.new(:timestamps, :last_contents)

    def initialize
      @windows = Hash.new { |h, k| h[k] = Window.new([], []) }
      @mutex = Mutex.new
    end

    # Returns a symbol describing the violation (:rate, :duplicate, :mentions)
    # or nil if the message is clean.
    def check(guild_id:, user_id:, content:, mention_count:, threshold:, interval_seconds:)
      @mutex.synchronize do
        key = [guild_id, user_id]
        window = @windows[key]
        now = Time.now

        window.timestamps.reject! { |t| now - t > interval_seconds }
        window.timestamps << now

        window.last_contents << content
        window.last_contents.shift while window.last_contents.size > 5

        return :mentions if mention_count >= 8

        if window.last_contents.size >= 3 && window.last_contents.last(3).uniq.size == 1 && !content.strip.empty?
          return :duplicate
        end

        if window.timestamps.size >= threshold
          window.timestamps.clear
          return :rate
        end

        nil
      end
    end

    def reset(guild_id:, user_id:)
      @mutex.synchronize { @windows.delete([guild_id, user_id]) }
    end
  end
end
