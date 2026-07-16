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

# ---------------------------------------------------------------------
# Slash command registration
# ---------------------------------------------------------------------
def register_commands(bot, guild_id)
  guild_opts = guild_id ? { server_id: guild_id.to_i } : {}

  bot.register_application_command(:warn, "Warn a user", **guild_opts) do |cmd|
    cmd.user("user", "The user to warn", required: true)
    cmd.string("reason", "Reason for the warning", required: false)
  end

  bot.register_application_command(:warnings, "List warnings for a user", **guild_opts) do |cmd|
    cmd.user("user", "The user to check", required: true)
  end

  bot.register_application_command(:clearwarnings, "Clear a user's warnings", **guild_opts) do |cmd|
    cmd.user("user", "The user to clear warnings for", required: true)
  end

  bot.register_application_command(:kick, "Kick a user", **guild_opts) do |cmd|
    cmd.user("user", "The user to kick", required: true)
    cmd.string("reason", "Reason for the kick", required: false)
  end

  bot.register_application_command(:ban, "Ban a user", **guild_opts) do |cmd|
    cmd.user("user", "The user to ban", required: true)
    cmd.string("reason", "Reason for the ban", required: false)
  end

  bot.register_application_command(:mute, "Mute a user", **guild_opts) do |cmd|
    cmd.user("user", "The user to mute", required: true)
    cmd.integer("minutes", "Duration in minutes (omit for indefinite)", required: false)
    cmd.string("reason", "Reason for the mute", required: false)
  end

  bot.register_application_command(:unmute, "Unmute a user", **guild_opts) do |cmd|
    cmd.user("user", "The user to unmute", required: true)
  end

  bot.register_application_command(:clear, "Bulk delete messages", **guild_opts) do |cmd|
    cmd.integer("count", "Number of messages to delete (1-100)", required: true)
  end

  bot.register_application_command(:modconfig, "View or edit auto-mod settings", **guild_opts) do |cmd|
    cmd.string("setting", "Setting to change", required: false, choices: {
                 "Spam threshold" => "spam_threshold",
                 "Spam interval (seconds)" => "spam_interval_seconds",
                 "Filter invites" => "filter_invites",
                 "Filter profanity" => "filter_profanity",
                 "Warn action threshold" => "warn_action_threshold",
                 "Warn action (mute/kick/ban)" => "warn_action"
               })
    cmd.string("value", "New value for the setting", required: false)
  end

  bot.register_application_command(:close, "Close the current modmail thread", **guild_opts) do |cmd|
    cmd.string("reason", "Reason for closing", required: false)
  end

  bot.register_application_command(:modhelp, "Show moderation command help", **guild_opts)
end

register_commands(bot, COMMAND_GUILD_ID)

# ---------------------------------------------------------------------
# Message routing: DMs -> modmail, modmail channels -> relay, else automod.
# Slash commands don't fire message events, so this is purely passive
# moderation + modmail relay now, no command parsing needed here.
# ---------------------------------------------------------------------
bot.message do |event|
  next if event.author&.current_bot?

  if event.channel.pm?
    modmail&.handle_dm(event)
    next
  end

  next unless event.server

  thread = db.thread_by_channel(channel_id: event.channel.id)
  if thread && thread[:status] == "open"
    modmail&.handle_staff_reply(event)
    next
  end

  config = db.config_for(event.server.id)
  content = event.message.content

  if config[:filter_invites] && ModBot::ContentFilter.contains_invite?(content)
    unless event.author.permission?(:manage_messages, event.channel)
      event.message.delete
      event.respond("#{event.author.mention} invite links aren't allowed here.", delete_after: 5)
      queue.enqueue(:log_action, { guild_id: event.server.id, user_id: event.author.id, action: "auto-delete", reason: "invite link" })
    end
  end

  if config[:filter_profanity] && ModBot::ContentFilter.profane?(content)
    event.message.delete
    event.respond("#{event.author.mention} let's keep it clean 🙂", delete_after: 5)
    moderation.warn(server: event.server, target: event.author, moderator: bot.profile, reason: "Profanity filter")
  end

  violation = spam_filter.check(
    guild_id: event.server.id,
    user_id: event.author.id,
    content: content,
    mention_count: event.message.mentions.size,
    threshold: config[:spam_threshold],
    interval_seconds: config[:spam_interval_seconds]
  )

  case violation
  when :rate
    moderation.mute(server: event.server, target: event.author, moderator: bot.profile,
                     reason: "Sending messages too quickly", duration_minutes: 10)
  when :duplicate
    moderation.warn(server: event.server, target: event.author, moderator: bot.profile, reason: "Repeated duplicate messages")
  when :mentions
    moderation.mute(server: event.server, target: event.author, moderator: bot.profile,
                     reason: "Mass mention flood", duration_minutes: 30)
  end
end

# ---------------------------------------------------------------------
# Slash command handlers
# ---------------------------------------------------------------------
bot.application_command(:warn) do |event|
  next unless require_permission(event, :kick_members)

  target = resolve_target(event, "user")
  next event.respond(content: "Couldn't find that user.", ephemeral: true) unless target

  reason = event.options["reason"] || "No reason given"
  member = invoking_member(event)

  count = moderation.warn(server: event.server, target: target, moderator: member, reason: reason)
  event.respond(content: "⚠️ Warned #{target.distinct} (#{count} total warning#{'s' unless count == 1}). Reason: #{reason}")
end

bot.application_command(:warnings) do |event|
  target = resolve_target(event, "user")
  next event.respond(content: "Couldn't find that user.", ephemeral: true) unless target

  rows = db.warnings_for(guild_id: event.server.id, user_id: target.id)
  next event.respond(content: "#{target.distinct} has no warnings.") if rows.empty?

  lines = rows.each_with_index.map { |w, i| "#{i + 1}. #{w[:reason]} — <t:#{w[:created_at].to_i}:R>" }
  event.respond(content: "**Warnings for #{target.distinct}:**\n#{lines.join("\n")}")
end

bot.application_command(:clearwarnings) do |event|
  next unless require_permission(event, :administrator)

  target = resolve_target(event, "user")
  next event.respond(content: "Couldn't find that user.", ephemeral: true) unless target

  moderation.clear_warnings(server: event.server, target: target, moderator: invoking_member(event))
  event.respond(content: "🧹 Cleared warnings for #{target.distinct}.")
end

bot.application_command(:kick) do |event|
  next unless require_permission(event, :kick_members)

  target = resolve_target(event, "user")
  next event.respond(content: "Couldn't find that user.", ephemeral: true) unless target

  reason = event.options["reason"] || "No reason given"
  moderation.kick(server: event.server, target: target, moderator: invoking_member(event), reason: reason)
  event.respond(content: "👢 Kicked #{target.distinct}. Reason: #{reason}")
end

bot.application_command(:ban) do |event|
  next unless require_permission(event, :ban_members)

  target = resolve_target(event, "user")
  next event.respond(content: "Couldn't find that user.", ephemeral: true) unless target

  reason = event.options["reason"] || "No reason given"
  moderation.ban(server: event.server, target: target, moderator: invoking_member(event), reason: reason)
  event.respond(content: "🔨 Banned #{target.distinct}. Reason: #{reason}")
end

bot.application_command(:mute) do |event|
  next unless require_permission(event, :kick_members)

  target = resolve_target(event, "user")
  next event.respond(content: "Couldn't find that user.", ephemeral: true) unless target

  # Muting can be slow the first time (creating the role + looping every
  # channel to set overwrites), so acknowledge immediately and edit in the
  # actual result once it's done rather than risk a 3-second interaction
  # timeout on larger servers.
  event.respond(content: "🔇 Muting #{target.distinct}...")

  duration = event.options["minutes"]
  reason = event.options["reason"] || "No reason given"

  moderation.mute(server: event.server, target: target, moderator: invoking_member(event), reason: reason, duration_minutes: duration)
  event.edit_response(content: "🔇 Muted #{target.distinct}#{duration ? " for #{duration} min" : ' indefinitely'}. Reason: #{reason}")
end

bot.application_command(:unmute) do |event|
  next unless require_permission(event, :kick_members)

  target = resolve_target(event, "user")
  next event.respond(content: "Couldn't find that user.", ephemeral: true) unless target

  moderation.unmute(server: event.server, target: target, moderator: invoking_member(event))
  event.respond(content: "🔊 Unmuted #{target.distinct}.")
end

bot.application_command(:clear) do |event|
  next unless require_permission(event, :manage_messages)

  count = event.options["count"].to_i.clamp(1, 100)
  event.channel.prune(count)
  event.respond(content: "🧹 Cleared #{count} messages.", ephemeral: true)
end

bot.application_command(:modconfig) do |event|
  next unless require_permission(event, :administrator)

  config = db.config_for(event.server.id)
  setting = event.options["setting"]
  value = event.options["value"]

  if setting.nil?
    next event.respond(content: "**Current config:**\n```#{config.reject { |k, _| k == :guild_id }.map { |k, v| "#{k}: #{v}" }.join("\n")}```", ephemeral: true)
  end

  next event.respond(content: "Provide a value to set.", ephemeral: true) unless value

  key = setting.to_sym
  coerced =
    case key
    when :filter_invites, :filter_profanity then %w[true yes on 1].include?(value.downcase)
    when :spam_threshold, :spam_interval_seconds, :warn_action_threshold then value.to_i
    else value
    end

  queue.enqueue(:update_config, { guild_id: event.server.id, fields: { key => coerced } }, wait: true)
  event.respond(content: "✅ Set `#{key}` to `#{coerced}`.")
end

bot.application_command(:close) do |event|
  next event.respond(content: "Modmail isn't configured on this bot.", ephemeral: true) unless modmail
  next unless require_permission(event, :manage_messages)

  modmail.close(event, event.options["reason"])
end

bot.application_command(:modhelp) do |event|
  event.respond(content: <<~HELP, ephemeral: true)
    **Moderation commands**
    `/warn user reason` — issue a warning
    `/warnings user` — list a user's warnings
    `/clearwarnings user` — clear a user's warnings (admin)
    `/kick user reason`
    `/ban user reason`
    `/mute user minutes reason` — omit minutes for indefinite
    `/unmute user`
    `/clear count` — bulk delete messages
    `/modconfig setting value` — view/edit auto-mod settings (admin)

    **Modmail**
    DM the bot to open a thread with staff. Staff reply by typing plain
    messages in the created channel; `/close reason` closes the thread.

    **Automatic protections:** invite link filter, profanity filter, message-rate spam detection, duplicate-message spam, mass-mention flooding, and auto-escalation after repeated warnings.
  HELP
end

# ---------------------------------------------------------------------
# Background sweep for expired timed mutes
# ---------------------------------------------------------------------
Thread.new do
  loop do
    sleep 60
    moderation.sweep_expired_mutes
  rescue StandardError => e
    puts "[Guard::MuteSweepError] #{e.message}"
  end
end

at_exit { queue.shutdown }

puts "Guard bot starting..."
bot.run
