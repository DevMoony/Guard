# frozen_string_literal: true

module ModBot
  # Lightweight content filters. The profanity list intentionally ships
  # short and mild by default — bot operators are expected to extend
  # BAD_WORDS with whatever list fits their community rather than the
  # bot silently shipping a large blocklist. Matching is word-boundary
  # aware and catches simple leetspeak substitutions.
  module ContentFilter
    BAD_WORDS = %w[
      badword1 badword2 badword3
    ].freeze

    INVITE_REGEX = %r{(discord\.gg|discord(?:app)?\.com/invite)/([a-zA-Z0-9-]+)}i
    LINK_REGEX = %r{https?://[^\s]+}i

    LEET_MAP = { "0" => "o", "1" => "i", "3" => "e", "4" => "a", "5" => "s", "7" => "t", "@" => "a", "$" => "s" }.freeze

    def self.normalize(text)
      text.downcase.gsub(/[013457@$]/) { |c| LEET_MAP.fetch(c, c) }
    end

    def self.profane?(text)
      normalized = normalize(text)
      BAD_WORDS.any? { |word| normalized.match?(/\b#{Regexp.escape(word)}\b/) }
    end

    def self.contains_invite?(text)
      text.match?(INVITE_REGEX)
    end

    def self.contains_link?(text)
      text.match?(LINK_REGEX)
    end
  end
end
