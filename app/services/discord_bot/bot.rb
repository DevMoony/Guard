# frozen_string_literal: true

require "discordrb"
require "dotenv/load"
require_relative "lib/database"
require_relative "lib/write_queue"
require_relative "lib/spam_filter"
require_relative "lib/content_filter"
require_relative "lib/moderation"
require_relative "lib/modmail"

LOG_CHANNEL_NAME = ENV.fetch("MOD_LOG_CHANNEL_NAME", "mod-log")
MUTED_ROLE_NAME = ENV.fetch("MUTED_ROLE_NAME", "Muted")
MODMAIL_GUILD_ID = ENV["MODMAIL_GUILD_ID"]
MODMAIL_CATEGORY_NAME = ENV.fetch("MODMAIL_CATEGORY_NAME", "Modmail")

# Slash commands can be registered per-guild (appear instantly, good for a
# single-server hobby bot) or globally (can take up to an hour to propagate
# everywhere). Defaults to the modmail guild if set; leave both env vars
# unset to register globally instead.
COMMAND_GUILD_ID = ENV["COMMAND_GUILD_ID"] || MODMAIL_GUILD_ID

db = ModBot::Database.new
queue = ModBot::WriteQueue.new(db) # single writer thread; see lib/write_queue.rb
spam_filter = ModBot::SpamFilter.new

bot = Discordrb::Bot.new(
  token: ENV.fetch("DISCORD_BOT_TOKEN"),
  intents: %i[server_messages server_members servers direct_messages]
)

moderation = ModBot::Moderation.new(bot: bot, db: db, queue: queue, muted_role_name: MUTED_ROLE_NAME, log_channel_name: LOG_CHANNEL_NAME)

modmail =
  if MODMAIL_GUILD_ID
    ModBot::Modmail.new(bot: bot, db: db, queue: queue, guild_id: MODMAIL_GUILD_ID, category_name: MODMAIL_CATEGORY_NAME)
  else
    puts "[Guard::Modmail] MODMAIL_GUILD_ID not set in .env — modmail is disabled."
    nil
  end

# ---------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------

# Slash command interactions give you the invoking User, not a guild Member —
# permission checks need the Member, so resolve it explicitly.
def invoking_member(event)
  event.server&.member(event.user.id)
end

def require_permission(event, permission)
  member = invoking_member(event)
  return true if member&.permission?(permission, event.channel)

  event.respond(content: "🚫 You don't have permission to do that (`#{permission}`).", ephemeral: true)
  false
end

# USER-type slash command options resolve to a Member/User object in most
# discordrb versions, but fall back to treating it as a raw ID just in case.
def resolve_target(event, key)
  raw = event.options[key]
  return nil unless raw

  return raw if raw.respond_to?(:id) && raw.respond_to?(:roles)

  id = raw.to_s[/\d+/]
  return nil unless id

  event.server&.member(id.to_i)
end
