# frozen_string_literal: true

module ModBot
    # A minimal but complete modmail: a user DMs the bot, a private channel
    # is created for them under the configured Modmail category, and staff
    # replies in that channel get relayed back to the user's DMs. all state
    # (which channel maps to which user, open/closed status) lives in SQLite
    # via WriteQueue so it survives restarts and isn't vulnerable to concurrent
    # writes from multiple simultaneous modmail conversations.
    class Modmail
        def initialize(bot:, db:, queue:, guild_id:, category_name:)
            @bot = bot
            @db = db
            @queue = queue
            @guild_id = guild_id.to_i
            @category_name = category_name
        end

        def guild
            @bot.server(@guild_id)
        end

        # Called for any message received in a DM channel.
        def handle_dm(event)
            user = event.author
            content = event.message.content
            return if content.strip.empty?
            return unless guild

            thread = @db.open_thread_for_user(user_id: user.id) || create_thread(user)
            channel = guild.channel(thread[:channel_id])

            unless channel
                event.respond("⚠️ Sorry, I couldn't reach the mod team right now — please try again shortly.")
                return # rubocop:disable Style/RedundantReturn
            end

            relay_to_staff(channel, user, content)
            @queue.enqueue(:log_modmail_message, { thread_id: thread[:id], author_id: user.id, is_staff: false, content: content })
        end

        # Called for any message sent inside a channel that turns out to be an
        # open modmail thread. Plain messages (not bot commands) are relayed
        # to the user's DMs automatically.
        def handle_staff_reply(event)
            return if event.author&.current_bot?

            content = event.message.content
            return if content.strip.empty? # rubocop:disable Style/RedundantReturn

            thread = @db.thread_by_channel(channel_id: event.channel.id)
            return unless thread && thread[:status] == "open" # rubocop:disable Style/RedundantReturn

            target_user = @bot.user(thread[:user_id])
            unless target_user
                event.respond("⚠️ Couldn't find that user — they may have left all mutual servers.")
                return # rubocop:disable Style/RedundantReturn
            end

            relay_to_user(target_user, event.author, content)
            @queue.enqueue(:log_modmail_message, { thread_id: thread[:id], author_id: event.author.id, is_staff: true, content: content })
        end

        # `/close [reason]` inside a modmail channel.
        def close(event, reason)
            thread = @db.thread_by_channel(channel_id: event.channel.id)
            unless thread && thread[:status] == "open"
                event.respond(content: "This isn't an open modmail channel.", ephemeral: true)
                return # rubocop:disable Style/RedundantReturn
            end

            @queue.enqueue(:close_modmail_thread, { id: thread[:id] }, wait: true)

            target_user = @bot.user(thread[:user_id])
            if target_user
                begin
                    dm = target_user.pm
                    dm.send_embed do |embed|
                        embed.title = "🔒 Modmail thread closed"
                        embed.description = reason || "A staff member has closed this thread."
                        embed.colour = 0x95A5A6
                        embed.timestamp = Time.now
                    end
                rescue StandardError => e
                    warn "[Guard::Modmail] failed to notify user of closure: #{e.message}"
                end
            end

            begin
                event.channel.name = "closed-#{event.channel.name.sub(/\Amodmail-/, '')}"
                everyone = guild&.everyone_role
                event.channel.define_overwrite(everyone, 0, 0x0000_0800) if everyone # deny SEND_MESSAGES
            rescue StandardError => e
                warn "[Guard::Modmail] failed to archive channel: #{e.message}"
            end

            event.respond(content: "🔒 Thread closed#{reason ? " — #{reason}" : ''}.")
        end

        private

        def create_thread(user)
            category = ensure_category
            channel = guild.create_channel("modmail-#{sanitize(user.username)}", 0, parent: category&.id)

            @queue.enqueue(
                :create_modmail_thread,
                { guild_id: @guild_id, user_id: user.id, channel_id: channel.id },
                wait: true
            )

            channel.send_embed do |embed|
                embed.title = "📬 New modmail thread"
                embed.description = "**User:** #{user.distinct} (`#{user.id}`)\n\n" \
                                     "Reply in this channel to respond — plain messages are relayed to the user automatically. " \
                                     "Use `/close [reason]` to close."
                embed.colour = 0x3498DB
                embed.timestamp = Time.now
            end

            @db.thread_by_channel(channel_id: channel.id)
        end

        def ensure_category
            return nil unless guild

            guild.channels.find { |c| c.category? && c.name == @category_name } ||
                guild.create_channel(@category_name, 4) # type 4 = category
        rescue StandardError => e
            warn "[Guard::Modmail] failed to create/find category: #{e.message}"
            nil
        end

        def relay_to_staff(channel, user, content)
            channel.send_embed do |embed|
              embed.author = Discordrb::Webhooks::EmbedAuthor.new(name: user.distinct, icon_url: user.avatar_url)
              embed.description = content
              embed.colour = 0x2ECC71
              embed.timestamp = Time.now
              embed.footer = Discordrb::Webhooks::EmbedFooter.new(text: "User message")
            end
        end

        def relay_to_user(user, staff, content)
            dm = user.pm
            dm.send_embed do |embed|
              embed.author = Discordrb::Webhooks::EmbedAuthor.new(name: "#{staff.distinct} (staff)", icon_url: staff.avatar_url)
              embed.description = content
              embed.colour = 0xE74C3C
              embed.timestamp = Time.now
            end
        rescue StandardError => e
            warn "[Guard::Modmail] failed to relay reply to user: #{e.message}"
        end

        def sanitize(name)
            name.downcase.gsub(/[^a-z0-9\-]/, "-").slice(0, 24)
        end
    end
end
