# frozen_string_literal: true

# ============================================================================
# objective (the bounty cycle for the hunting bounties, inside the engine)
# ============================================================================

#
# A loop over Lich's Bounty task: nothing assigned, get one from the
# taskmaster; an assignment, ask the guard, furrier or gem dealer for the
# details; a hunting task, switch to the creature's profile and let the
# engine hunt until the completion rule says done; done, rest, turn in,
# heal, sell, bank; repeat. Objective::Bounty is that cycle as a behavior
# at priority 18, above Rest.
#
# The guild work is libeo's (EO::Guild): the taskmaster, the guards, the
# assignment NPCs, the task location, the task policy and the completion
# rule. Those calls walk and block; they run only in the town phases,
# while the hunt is not in control. This file keeps the cycle: which
# phase follows which, the hunt handoff, the group verdict and the rest.
#
# The task types that are hunts (cull, dangerous, bandit, skin, gem, an
# heirloom to loot, a rescue until the child is found) run here, herb
# tasks (libeo's forage), and the child's walk to a guard (libeo's
# Rescue::Walk, a step a tick). Heirloom search and escort are not run
# yet: a wanted one stops the cycle with :unsupported_bounty.
#
# ;eohunter bounties loads it and drives it (EOHunter.run_bounties): a
# hunt is a new engine built from the task's profile. Solo only, and on
# ebounty's settings until eohunter has its own.
#
module EO::Engine
  # Long-running goals above Rest that decide what the hunt is for.
  module Objective
    # The bounty cycle's policy, stages and guild calls.
    module Bounty
      # The task types the engine hunts. An heirloom task is a hunt only
      # when it says to loot the item (Predicates.stage).
      HUNTED = %i[bandit cull dangerous dangerous_spawned skin gem rescue].freeze
      # The task types a guard answers: the assignments that become a
      # hunt, a task done and reported to a guard, a found heirloom.
      GUARDED = %i[bandit_assignment creature_assignment heirloom_assignment rescue_assignment guard heirloom_found].freeze
      # The assignment types an NPC other than a guard answers, and which.
      ASSIGNMENTS = { skin_assignment: :furrier, gem_assignment: :jeweler, herb_assignment: :herbalist }.freeze
      # Seconds a forage that came up short waits for the rooms to recover
      # (ebounty forage_return).
      FORAGE_RECOVERY = 180
      # A room's forage slots, all of which 604's evoke restores.
      FORAGE_SLOTS = 5

      # The settings the cycle reads, from ebounty.yaml for now. Profiles
      # are the per-letter creature lists (names_a, profile_a, kill_a).
      #
      # @!attribute types
      #   @return [Array<String>] bounty_types: the setup names wanted
      # @!attribute default_profile
      #   @return [String, nil] the profile hunted with keep_hunting
      # @!attribute bandits_profile
      #   @return [String, nil] the profile for bandit tasks
      # @!attribute kill_bandits
      #   @return [Boolean] hunt only the bandits on a bandit task
      # @!attribute profiles
      #   @return [Hash{String => Hash}] letter => :names, :profile, :kill
      # @!attribute creature_exclude
      #   @return [Array<String>] creature names to remove
      # @!attribute herb_exclude
      #   @return [Array<String>] herb names to remove
      # @!attribute gem_exclude
      #   @return [Array<String>] gem names to remove
      # @!attribute location_exclude
      #   @return [Array<String>] area names to remove
      # @!attribute remove_heirloom
      #   @return [Boolean] hand back an heirloom task whose item is not found
      # @!attribute exp_pause
      #   @return [Boolean] rest as soon as the task is done
      # @!attribute fried
      #   @return [Integer] the mind percent a task is finished at under exp_pause
      # @!attribute keep_hunting
      #   @return [Boolean] hunt the default profile through the cooldown
      # @!attribute once_and_done
      #   @return [Boolean] stop after one bounty
      # @!attribute new_bounty_on_exit
      #   @return [Boolean] take the next task before stopping
      # @!attribute selling_script
      #   @return [String] the script run to sell, default eloot
      # @!attribute healing_script
      #   @return [String] the script run to heal, default eherbs
      # @!attribute skip_healing
      #   @return [Boolean] never run the healing script
      # @!attribute extra_skin
      #   @return [Integer] skins gathered beyond the task's count
      # @!attribute use_vouchers
      #   @return [Boolean] expedite after a removal
      # @!attribute boost_type
      #   @return [String, nil] the Bounty Boost kind asked for
      # @!attribute ranger_track
      #   @return [Boolean] a Ranger tracks the bounty creature
      # @!attribute wander_wait
      #   @return [Float] seconds between wander steps, handed to the hunt
      # @!attribute bad_rooms
      #   @return [Array<Integer>] lich room ids left out of a task's area
      # @!attribute keep_silver
      #   @return [Integer] silver kept back from the deposit
      # @!attribute basic
      #   @return [Boolean] bank straight after the turn-in, no heal or sell
      # @!attribute chain_planar
      #   @return [Boolean] rub the brooch's planar orb right before a turn-in, when not up
      # @!attribute chain_order
      #   @return [Boolean] rub the brooch's order orb right before a turn-in, when not up
      # @!attribute chain_elemental
      #   @return [Boolean] spend a chaos roll of elemental when a gem or heirloom task starts
      # @!attribute rescue_disablers
      #   @return [Boolean] cast a disabler on hostiles met on the child's walk
      # @!attribute rescue_min_mana
      #   @return [Integer] mana never spent below on the walk's disablers
      # @!attribute rescue_disabler
      #   @return [Integer] a disabler to use instead of choosing, 0 for none
      # @!attribute forage_options
      #   @return [Array<String>] ebounty's forage_options: helper spells, hiding, running
      # @!attribute fill_head
      #   @return [Boolean] a task ready to turn in with no hunt behind it (the
      #     one held at start, a forage) and the mind under 95%: hunt the
      #     default profile to a full head first
      # @!attribute heal_first_health
      #   @return [Integer] below this health percent (or bleeding), heal
      #     before turning in rather than after
      # @!attribute chain_reducers
      #   @return [Array<String>] after a turn-in over the cap, the first of these that works:
      #     longterm, spirit
      Policy = Struct.new(:types, :default_profile, :bandits_profile, :kill_bandits, :profiles, :creature_exclude, :herb_exclude,
                          :gem_exclude, :location_exclude, :remove_heirloom, :exp_pause, :fried, :keep_hunting, :once_and_done,
                          :new_bounty_on_exit, :selling_script, :healing_script, :skip_healing, :extra_skin, :use_vouchers, :boost_type,
                          :ranger_track, :wander_wait, :bad_rooms, :keep_silver, :basic, :chain_planar, :chain_order,
                          :chain_elemental, :chain_reducers, :fill_head, :heal_first_health, :forage_options, :rescue_disablers,
                          :rescue_min_mana, :rescue_disabler,
                          keyword_init: true) do
        def initialize(types: [], default_profile: nil, bandits_profile: nil, kill_bandits: false, profiles: {}, creature_exclude: [],
                       herb_exclude: [], gem_exclude: [], location_exclude: [], remove_heirloom: false, exp_pause: false, fried: 100,
                       keep_hunting: false, once_and_done: false, new_bounty_on_exit: false, selling_script: 'eloot',
                       healing_script: 'eherbs', skip_healing: false, extra_skin: 0, use_vouchers: false, boost_type: nil,
                       ranger_track: false, wander_wait: 0.5, bad_rooms: [], keep_silver: 0, basic: false, chain_planar: false,
                       chain_order: false, chain_elemental: false, chain_reducers: [], fill_head: false,
                       heal_first_health: 50, forage_options: [], rescue_disablers: true,
                       rescue_min_mana: 0, rescue_disabler: 0) = super

        # The policy from an ebounty.yaml file; a missing file is empty.
        #
        # @param path [String] the yaml file
        # @param uid_ids [#call] (uid) -> [lich ids], for the bad rooms
        # @return [Policy]
        def self.load(path, uid_ids: nil)
          require 'yaml'
          raw = File.exist?(path) ? (YAML.safe_load_file(path, permitted_classes: [Symbol]) || {}) : {}
          from(raw, uid_ids: uid_ids)
        end

        # The policy from ebounty.yaml's hash: the letter profiles a..j,
        # bad_room1..12 resolved to lich ids, blanks to nil, flags to
        # booleans. fried and keep_silver are not ebounty's and keep
        # their defaults.
        #
        # @param raw [Hash] the yaml contents, keys strings or symbols
        # @param uid_ids [#call, nil] (uid) -> [lich ids], for the bad rooms
        # @return [Policy]
        def self.from(raw, uid_ids: nil)
          s = raw.to_h { |k, v| [k.to_s, v] }
          profiles = ('a'..'j').to_h { |l| [l, { names: s["names_#{l}"].to_s, profile: s["profile_#{l}"].to_s, kill: s["kill_#{l}"] ? true : false }] }
          bad = (1..12).flat_map { |i| s["bad_room#{i}"].to_s.split(/,\s*/) }.map { |r| room_id(r, uid_ids) }.compact
          list = ->(key) { Array(s[key]).map(&:to_s) }
          new(types: list.call('bounty_types'), default_profile: blank(s['default_profile']), bandits_profile: blank(s['bandits_profile']),
              kill_bandits: s['kill_bandits'] ? true : false, profiles: profiles,
              creature_exclude: list.call('creature_exclude'), herb_exclude: list.call('herb_exclude'), gem_exclude: list.call('gem_exclude'),
              location_exclude: list.call('location_exclude'), remove_heirloom: s['remove_heirloom'] ? true : false,
              exp_pause: s['exp_pause'] ? true : false, keep_hunting: s['keep_hunting'] ? true : false, once_and_done: s['once_and_done'] ? true : false,
              new_bounty_on_exit: s['new_bounty_on_exit'] ? true : false, selling_script: blank(s['selling_script']) || 'eloot',
              healing_script: blank(s['healing_script']) || 'eherbs', skip_healing: s['skip_healing'] ? true : false, extra_skin: s['extra_skin'].to_i,
              use_vouchers: s['use_vouchers'] ? true : false, boost_type: blank(s['boost_type']), ranger_track: s['ranger_track'] ? true : false,
              wander_wait: (s['wander_wait'] || 0.5).to_f, bad_rooms: bad, basic: s['basic'] ? true : false,
              forage_options: list.call('forage_options'))
        end

        # A setting as a string, or nil when empty.
        #
        # @param value [Object, nil] the raw setting
        # @return [String, nil]
        def self.blank(value) = value.to_s.strip.empty? ? nil : value.to_s

        # A bad_room entry as a lich id: a number as is, a "u" uid through
        # +uid_ids+, anything else nil.
        #
        # @param value [String, Integer] the entry
        # @param uid_ids [#call, nil] (uid) -> [lich ids]
        # @return [Integer, nil]
        def self.room_id(value, uid_ids)
          v = value.to_s.strip
          return v.to_i if v =~ /\A\d+\z/
          return uid_ids&.call(v[1..].to_i)&.first if v =~ /\Au\d+\z/i

          nil
        end

        # libeo's task policy: what the guild may hand us.
        #
        # @return [EO::Guild::TaskPolicy]
        def task_policy
          ::EO::Guild::TaskPolicy.new(types: types, creature_exclude: creature_exclude, herb_exclude: herb_exclude,
                                      gem_exclude: gem_exclude, location_exclude: location_exclude, remove_heirloom: remove_heirloom,
                                      use_boosts: !boost_type.nil?, boost_type: boost_type, use_vouchers: use_vouchers,
                                      extra_skin: extra_skin)
        end

        # libeo's completion rule for a task. A task is finished at the
        # fried mind only under exp_pause; otherwise (and always with
        # keep_hunting) the mind is not waited for. ebounty set_eval.
        #
        # @param task [Lich::Gemstone::Bounty::Task, nil]
        # @return [EO::Guild::Completion::Rule]
        def rule(task)
          mind = keep_hunting || !exp_pause ? 101 : fried.to_i
          # a skin task's bundle is counted as skins go into it, so it is
          # not left at nothing while hidden, nor measured every check
          tally = task&.type == :skin ? ::EO::Guild::Completion::BundleTally.new(task.requirements.to_h[:skin]) : nil
          ::EO::Guild::Completion::Rule.new(task: task, mind_needed: exp_pause ? mind : 100, count_mind: [mind, 100].min,
                                            extra_skin: extra_skin, keep_hunting: keep_hunting, tally: tally)
        end

        # The letter whose names match, else the bandits profile, else
        # nil (keep_hunting hunts the default).
        #
        # @param creature [String] the task's creature, or 'bandits'
        # @return [Array(String, Boolean), nil] the profile name and
        #   whether only the bounty creature is hunted
        def profile_for(creature)
          if creature == 'bandits'
            return nil if bandits_profile.nil?

            return [bandits_profile, kill_bandits]
          end
          letter = profiles.keys.find { |l| !profiles[l][:names].empty? && profiles[l][:names] =~ /#{Regexp.escape(creature.to_s)}/i }
          return nil if letter.nil? || profiles[letter][:profile].empty?

          [profiles[letter][:profile], profiles[letter][:kill]]
        end
      end

      # The pure question of the cycle: where a task stands.
      module Predicates
        module_function

        # Where the cycle is for a task: :none, :turn_in (the taskmaster),
        # :failed, :guard (a guard answers), :furrier, :jeweler or
        # :herbalist (that NPC answers), :hunt, :forage, or :other (a type
        # the engine does not run).
        #
        # @param task [Lich::Gemstone::Bounty::Task, nil]
        # @return [Symbol]
        def stage(task)
          type = task&.type
          return :none if type.nil? || type == :none
          return :turn_in if type == :taskmaster
          return :failed if type == :failed
          return :guard if GUARDED.include?(type)
          return ASSIGNMENTS[type] if ASSIGNMENTS.key?(type)
          return :hunt if HUNTED.include?(type)
          return :hunt if type == :heirloom && task.requirements.to_h[:action] == 'loot'
          return :forage if type == :herb
          return :rescue if type == :rescue_spawned

          :other
        end
      end

      # A profile's raw settings rewritten for a task, as ebounty rewrote
      # UserVars.op before starting the hunt (go_hunting): the targets
      # narrowed to the creature, or the creature added when the profile
      # does not name it; a bandit task's area as the hunting room, rally
      # point and boundaries. Bandit targets themselves are the Tracking
      # policy's. The raw hash is not changed.
      #
      # @param raw [Hash{String => Object}] the profile as read
      # @param creature [String, nil] the task's creature; nil or 'bandits' leaves the targets
      # @param only [Boolean] hunt nothing but the creature
      # @param area [EO::Guild::Location::Area, nil] a bandit task's area
      # @param wander_wait [Numeric, nil] seconds between wander steps in that area
      # @return [Hash{String => Object}]
      def self.hunt_profile(raw, creature: nil, only: false, area: nil, wander_wait: nil, **)
        raw = raw.dup
        if creature && creature != 'bandits'
          noun = creature.split.last.to_s.downcase
          entries = raw['targets'].to_s.split(/,\s*/).reject(&:empty?)
          named = entries.select { |e| e.downcase.include?(noun) }
          raw['targets'] = if only then (named.empty? ? [noun] : named).join(',')
                           elsif named.empty? then (entries + [noun]).join(',')
                           else raw['targets']
                           end
        end
        if area
          raw['hunting_room_id'] = area.start.to_s
          raw['rallypoint_room_ids'] = area.start.to_s
          raw['hunting_boundaries'] = area.boundaries.join(',')
          raw['wander_wait'] = wander_wait if wander_wait
        end
        raw
      end

      # The game side of the cycle, each call libeo's or Lich's. They walk
      # and block, and raise EO::Guild::Error when the guild cannot be
      # dealt with. The behavior takes another object with these methods
      # in the specs.
      module Guild
        module_function

        # @return [Lich::Gemstone::Bounty::Task, nil]
        def task = ::Lich::Gemstone::Bounty.current

        # @param policy [EO::Guild::TaskPolicy]
        # @return [String, nil] why the task should be handed back
        def reject?(task, policy) = policy.reject?(task)

        # @param policy [EO::Guild::TaskPolicy]
        def get(policy) = ::EO::Guild::Taskmaster.get(policy)

        def turn_in = ::EO::Guild::Taskmaster.ask(:turn_in)

        def failure = ::EO::Guild::Taskmaster.ask(:failure)

        # The removal, then a voucher when the policy allows one.
        #
        # @param policy [EO::Guild::TaskPolicy]
        def remove(policy) = ::EO::Guild::Taskmaster.remove(policy)

        # The town's guards, closing what the visit opened.
        #
        # @param task [Lich::Gemstone::Bounty::Task]
        # @param containers [Array<GameObj>] where a found heirloom may be
        # @return [Symbol] :changed, :unchanged or :heirloom_missing
        def guard(task, containers)
          visit = ::EO::Guild::Guards.ask(town: task.town, bounty_text: checkbounty.to_s, containers: containers)
          visit.opened.each { |id| (obj = GameObj[id]) && ::EO::Containers.close(obj) }
          visit.outcome
        end

        # @param kind [Symbol] :furrier, :jeweler or :herbalist
        # @param task [Lich::Gemstone::Bounty::Task]
        def assignment(kind, task) = ::EO::Guild::Assignments.ask(kind, town: task.town)

        # @param name [String] the task's area
        # @param avoid [Array<Integer>] rooms left out
        # @return [EO::Guild::Location::Area]
        def area(name, avoid:) = ::EO::Guild::Location.resolve(name, avoid: avoid)

        # The containers worn, from INVENTORY CONTAINERS (ebounty
        # check_inventory).
        #
        # @return [Array<GameObj>]
        def containers
          exist = /<a exist=(?:'|")(?<id>.*?)(?:'|") noun=(?:'|")(?<noun>.*?)(?:'|")>(?<name>.*?)<\/a>/
          lines = ::Lich::Util.quiet_command_xml('inventory containers', /You are (wearing|holding)/)
          lines.reject { |l| l =~ /You are holding/ }.flat_map { |l| l.scan(exist) }.uniq(&:first).map { |m| GameObj.new(*m) }
        end

        # The rule asked with what the game says now.
        #
        # @param rule [EO::Guild::Completion::Rule]
        # @param bandit [Boolean]
        # @param containers [Array<GameObj>]
        # @return [Boolean]
        def complete?(rule, bandit:, containers:)
          rule.complete?(bounty_text: checkbounty.to_s, mind_percent: World.finite_pct(::Lich::Gemstone::Experience.percent_fxp).to_i, bandit: bandit,
                         saturated: checkmind.to_s == 'saturated', cooldown: ::Lich::Gemstone::Effects::Cooldowns.active?('Next Bounty'),
                         containers: containers, npcs: GameObj.npcs.to_a, hidden: hidden?)
        end

        # What an herb task forages: the item FORAGE takes, the herb as the
        # task names it, how many, the rooms (nearest first, in the task's
        # area), the sack. ebounty forage_bounty.
        #
        # @param task [Lich::Gemstone::Bounty::Task]
        # @return [Hash] :item, :herb, :needed, :rooms, :sack, :town
        # @raise [EO::Guild::Error] no STOW container, or nowhere the herb grows
        def forage_plan(task)
          need = task.requirements.to_h
          herb = need[:herb].to_s
          # Lich fills StowList from STOW LIST; ebounty checks it at startup
          StowList.check(silent: true, quiet: true) unless StowList.checked?
          sack = StowList.stow_list[:default] or raise ::EO::Guild::Error, 'no default STOW container; STOW SET one'
          item = ::EO::Guild::Forage.forage_item(herb)
          rooms = ::EO::Guild::Forage.rooms(herb, item, need[:area].to_s.empty? ? 'nearest' : need[:area].to_s)
          raise ::EO::Guild::Error, "no mapped room where #{herb} grows in #{need[:area]}" if rooms.empty?

          Lich::Gemstone::Stance.change('defensive')
          { item: item, herb: herb, needed: need[:number].to_i, rooms: rooms, sack: sack, town: task.town }
        end

        # @param plan [Hash] from #forage_plan
        # @return [Integer] how many the sack holds
        def forage_held(plan) = ::EO::Guild::Forage.in_container(plan[:sack], plan[:item]).length

        # Walk to a forage room and say whether it can be worked: not run
        # from, claimed, slots left by FORAGE SENSE (unknown counts as some).
        #
        # @param room [Integer]
        # @param options [EO::Guild::Forage::Policy]
        # The slots FORAGE SENSE read are kept for #forage_slots.
        #
        # @return [Symbol] :ready, :empty (no slots), :run (creatures, and
        #   the run option), :claimed (Claim.mine? says another's), :void
        def forage_enter(room, options)
          ::EO.go2(room)
          seen = forage_look(room, options)
          ::EO::Engine::Events.emit(:bounty_forage_look, **seen)
          return :run if seen[:run]
          return :claimed unless seen[:mine]
          return :void if seen[:void]

          slots, lines = ::EO::Guild::Forage.sense
          @slots = slots
          ::EO::Engine::Events.emit(:bounty_forage_sense, room: room, slots: slots, lines: lines.map { |l| l.to_s.gsub(/<[^>]*>/, '').strip }.reject(&:empty?))
          return :empty if slots&.zero?

          empty_hands
          :ready
        end

        # The slots the last FORAGE SENSE read, nil when unknown.
        #
        # @return [Integer, nil]
        def forage_slots = @slots

        # What the room checks see on arriving, for the trace while the
        # forage is new: where go2 left us, Lich's claim, who it counts as
        # others, the creatures, a black void.
        #
        # @return [Hash]
        def forage_look(room, options)
          { room: room, here: Room.current&.id, mine: Claim.mine? ? true : false, others: Array(Claim.others).map(&:to_s),
            claimed_room: Claim.claimed_room, targets: GameObj.targets.to_a.map(&:name), run: ::EO::Guild::Forage.run?(options),
            void: GameObj.loot.to_a.any? { |i| i.name =~ /black void/ } }
        end

        # One FORAGE, with the helper spells first.
        #
        # @return [Symbol] as EO::Guild::Forage.forage_once
        def forage_step(plan, options, creatures)
          ::EO::Guild::Forage.settle_in(options, creatures)
          result = ::EO::Guild::Forage.forage_once(plan[:item], plan[:sack])
          ::EO::Engine::Events.emit(:bounty_forage_try, room: Room.current&.id, item: plan[:item], result: result)
          result
        end

        def forage_leave(options) = ::EO::Guild::Forage.leave_room(options)

        def forage_finish(options) = ::EO::Guild::Heirloom::Spells.stop_peace(options)

        def forage_hurt?(options) = ::EO::Guild::Forage.hurt?(options)

        def forage_run?(options) = ::EO::Guild::Forage.run?(options)

        # 604's evoke restores an empty room's slots, once an hour.
        def forage_evoke?(options) = ::EO::Guild::Forage.evoke_bounty?(options)

        # @param room [Integer] walk back to it
        def go(room) = ::EO.go2(room)

        # The child's walk to a guard, ready to step: the child, the guard
        # nearest its home, the disablers, the step script; go2's seeking
        # off for the walk. echild, by way of libeo's Rescue.
        #
        # @param policy [Policy]
        # @param untargetable [Array<String>] creatures TARGET refuses, learned
        # @return [EO::Guild::Rescue::Walk] started
        # @raise [EO::Guild::Error] no child in the room, or no step script
        def rescue_walk(policy, untargetable)
          child = ::EO::Guild::Rescue.find_child or raise ::EO::Guild::Error, 'no child here; go to the room the child is in and start again'
          step = %w[move2 step2].find { |name| File.exist?(File.join(SCRIPT_DIR, "#{name}.lic")) } or
            raise ::EO::Guild::Error, 'the walk needs move2.lic (or step2.lic) in the scripts folder'
          points = ::EO::Guild::Rescue.dropoffs
          disablers = ::EO::Guild::Disablers::Policy.new(enabled: policy.rescue_disablers, min_mana: policy.rescue_min_mana,
                                                         forced: policy.rescue_disabler, untargetable: untargetable)
          @seeking = $go2_use_seeking
          $go2_use_seeking = false
          walk = ::EO::Guild::Rescue::Walk.new(child: child, to: ::EO::Guild::Rescue.destination(points), points: points,
                                               disablers: disablers, step: step)
          walk.start
          walk
        end

        # @param walk [EO::Guild::Rescue::Walk]
        # @return [Symbol] as Walk#step
        def rescue_step(walk) = walk.step

        # The walk over: its watch off, 1011 stopped, go2's seeking back.
        def rescue_finish(walk)
          walk&.finish
          $go2_use_seeking = @seeking
        end

        # A garrote: the child is left behind until it heals. ebounty.
        def garroted? = cutthroat? ? true : false

        # @return [Integer, nil] the room we are in
        def room_id = Room.current&.id

        # Give what the sack holds of the herb to the town's herbalist.
        #
        # @param plan [Hash]
        def give_herbs(plan)
          herbs = ::EO::Guild::Forage.in_container(plan[:sack], plan[:herb])
          ::EO::Guild::Forage.give(herbs, plan[:town]) unless herbs.empty?
        end

        # @return [Float] field experience as a percent of its cap
        def mind_percent = World.finite_pct(::Lich::Gemstone::Experience.percent_fxp)

        # @param below [Integer] a health percent
        # @return [Boolean] hurt badly enough to heal before anything else
        def dying?(below) = Char.percent_health.to_i < below.to_i || bleeding?

        # @return [Boolean] field experience over its cap: no turn-in yet
        def over_cap? = ::EO::Chain.over_cap?

        # @param policy [Policy]
        # @return [Hash{Symbol => Symbol}] the rubs, as Chain.before_turn_in
        def before_turn_in(policy) = ::EO::Chain.before_turn_in(planar: policy.chain_planar, order: policy.chain_order)

        # @param policy [Policy]
        # @return [Symbol, nil] the reducer used
        # @param window [Numeric] minutes the overflow has to absorb in
        def reduce(policy, window:) = ::EO::Chain.reduce(policy.chain_reducers, window: window)

        # @return [Symbol, nil] the brooch's answer to a spirit reducer
        def brooch_said = ::EO::Chain.brooch_said

        # @return [Hash] what the reducer decision sees
        def chain_reading(window:) = ::EO::Chain.reading(window: window)

        # @return [Symbol, nil] as Chain.elemental
        def elemental = ::EO::Chain.elemental

        # To the bank and deposit all but +keep+ silver.
        #
        # @param keep [Integer]
        # @return [Integer, nil] as Lich's Bank.deposit, nil when nothing went
        def bank(keep)
          amount = ::Lich::Gemstone::Currency.silver(refresh: true).to_i - keep.to_i
          return nil unless amount.positive?

          ::EO.go2('bank')
          ::Lich::Gemstone::Bank.deposit(keep.to_i.positive? ? amount : :all)
        end
      end
    end
  end

  module Behaviors
    # The bounty cycle, one phase per tick, above Rest. Between the town
    # phases it holds no control: the hunt is everyone else's, on the
    # creature's profile the hooks swapped in.
    class Bounty < Behavior
      # @param policy [Objective::Bounty::Policy]
      # @param hooks [Hash]
      # @option hooks [#call] :switch (profile, creature:, only:, bandits:, area:, track:, wander_wait:) swaps the profile in
      # @option hooks [#call] :rest answers the current Rest behavior
      # @option hooks [#call] :stop (reason) stops the script
      # @param group [Group::Leader, nil]
      # @param guild [#task, #get, ...] the game side; default Objective::Bounty::Guild
      # @param scripts [Object, nil] start(name, args), running?(name); default Rest::LichScripts
      # @param clock [#now] the time source
      def initialize(policy:, hooks:, group: nil, guild: nil, scripts: nil, clock: Time)
        super()
        @policy = policy
        @task_policy = policy.task_policy
        @hooks = hooks
        @group = group
        @guild = guild || EO::Engine::Objective::Bounty::Guild
        @scripts = scripts || EO::Engine::Behaviors::Rest::LichScripts
        @clock = clock
        @phase = :check
        @task = nil
        @rule = nil
        @containers = nil
        @noticed_at = nil
      end

      # @!attribute [r] phase
      #   @return [Symbol] :check, :get, :remove, :guard, :assignment, :hunt, :turn_in_wait,
      #     :turn_in, :reduce, :failure, :heal, :sell, :script, :bank, :wait_cooldown or :finish
      # @!attribute [r] task
      #   @return [Object, nil] Lich's Bounty task as of the last check
      attr_reader :phase, :task

      # Rest's phases once the fog or walk out of the hunting area is done:
      # the way home, its resting scripts, resting.
      TOWN_LEG = %i[resting_room resting_prep resting_prep_own rested resting].freeze

      # @return [Integer] 18, above Rest
      def priority = 18

      # @return [String] 'bounty'
      def name = 'bounty'

      # The town phases walk for minutes; the budget counts commands sent.
      #
      # @return [nil] no fire budget
      def fire_budget = nil

      # The report's state for a group member.
      #
      # @param _world [World] unused
      # @return [Symbol] :none, :hunting, :complete or :failed
      def state(_world)
        task = @guild.task
        case EO::Engine::Objective::Bounty::Predicates.stage(task)
        when :none then :none
        when :failed then :failed
        when :turn_in, :guard then :complete
        when :hunt then done?(task) ? :complete : :hunting
        else :none
        end
      end

      # Always in a town phase. In the hunt: the group's verdict first (a
      # lost member ends the hunt), then ours again once the task is done
      # and Rest has us resting, or the task went away, or keep_hunting's
      # cooldown is over at rest. A done task sends Rest home at once.
      #
      # @param world [World]
      # @return [Boolean]
      def wants_control?(world)
        return resting_home? if @phase == :rest_home
        # a creature in the forage room the hunt wants is fought by it
        # (Engage), not foraged through; one it does not want, the forage
        # leaves the room for (see #forage)
        return false if @phase == :forage && @room && fights?(world)
        return true unless @phase == :hunt

        task = @guild.task
        # the child found: rescued at once, no rest first
        return true if task&.type == :rescue_spawned || (@task&.type == :rescue && done?(task))

        # done sticks for the hunt: the mind the rule waits for drains while
        # Rest walks home and rests, and the turn-in must not wait on it again
        done = @finished ||= done?(task)
        if @group && !@group.solo?
          case @group.verdict(done ? :complete : :hunting)
          when :member_lost
            @group.end_hunt(:member_lost)
            @hooks[:stop].call(:member_lost)
            return false
          when :bounty_complete then done = true
          end
        end
        rest = @hooks[:rest].call
        # the room is cleared first: a creature the hunt still fights here
        # holds the rest, and its corpse goes to Loot like any other, so
        # the final loot is not left with a live one and nothing to loot
        if done && !@rested && !(world.room && fights?(world))
          # the rule already waited for the mind it wants, so a done task
          # rests now, as bigshot's bounty mode did when bounty_eval said
          # so; a profile that never rests on its own (fried 101) would
          # otherwise hunt on with the task done
          rest.rest!('bounty complete.') if rest.respond_to?(:rest!) && !rest.resting?
          @rested = true
        end
        resting = rest.respond_to?(:phase) && rest.phase == :resting
        # a done task is turned in as soon as Rest has us out of the
        # hunting area, before its walk home and resting scripts; those
        # come after the turn-in (see #home)
        return true if done && rest.respond_to?(:phase) && TOWN_LEG.include?(rest.phase)
        return true if EO::Engine::Objective::Bounty::Predicates.stage(task) == :none && !@keep_hunting
        return true if @keep_hunting && world.me.cooldown_time_left('Next Bounty') <= 0 && resting

        false
      end

      # One step of the phase in progress.
      #
      # @param world [World]
      # @return [Actions::Result, nil] the step's result, nil when only waiting
      def tick(world)
        @world = world
        case @phase
        when :check then check(world)
        when :get then town(:get) { @guild.get(@task_policy) }
        when :remove then town(:remove) { @guild.remove(@task_policy) }
        when :turn_in then turn_in
        when :reduce then reduce(world)
        when :failure then town(:failure) { @guild.failure }
        when :guard then guard
        when :assignment then town(:assignment) { @guild.assignment(@assignment, @task) }
        when :forage then forage(world)
        when :forage_done then forage_done
        when :rest_home then @phase = @after_rest; nil
        when :forage_heal then run_script(@policy.healing_script, nil, next_phase: :forage_back)
        when :forage_back then forage_back
        when :give_herbs then give_herbs
        when :forage_wait then forage_wait
        when :wait_ready then wait_ready
        when :rescue then rescue_child
        when :rescue_back then rescue_back
        when :hunt then hunt_over
        when :turn_in_wait then turn_in_wait(world)
        when :heal_first then run_script(@policy.healing_script, nil, next_phase: :turn_in_wait)
        when :shop then shop
        when :next_task then next_task(world)
        when :home then home
        when :heal then heal(world)
        when :sell then sell
        when :script then wait_script
        when :bank then bank
        when :wait_cooldown then wait_cooldown(world)
        when :finish then finish(world)
        end
      end

      private

      # Where to next, from the task: hand it back, get one, turn it in,
      # ask about it, or hunt it.
      def check(world)
        @task = @guild.task
        @rule&.tally&.remove
        @rule = nil
        @rested = false
        @bandits = false
        @keep_hunting = false
        @finished = false
        @filling = false
        stage = EO::Engine::Objective::Bounty::Predicates.stage(@task)
        Events.emit(:bounty_stage, stage: stage, type: @task&.type)
        if %i[none turn_in failed].none?(stage) && (why = @guild.reject?(@task, @task_policy))
          Events.emit(:bounty_removing, type: @task.type, reason: why)
          @phase = :remove
          return nil
        end
        @phase = case stage
                 when :none then world.me.cooldown_time_left('Next Bounty').positive? ? :wait_cooldown : :get
                 when :turn_in
                   return fill_head if fill_head?

                   :turn_in_wait
                 when :failed then :failure
                 when :guard then :guard
                 when :forage then :forage
                 when :rescue then :rescue
                 when :furrier, :jeweler, :herbalist
                   @assignment = stage
                   :assignment
                 when :hunt then return start_hunt
                 else
                   Events.emit(:bounty_unsupported, type: @task.type)
                   @hooks[:stop].call(:unsupported_bounty)
                   :check
                 end
        nil
      end

      # A task ready to turn in that no hunt filled the head for (held at
      # start, or foraged), the toggle on, and the mind under 95%: a full
      # head is worth more at the turn-in.
      def fill_head?
        !@hunted && @policy.fill_head && @policy.default_profile && @guild.mind_percent < 95
      end

      # Hunt the default profile until the rule says done: the task is
      # already done, so that is the full head.
      def fill_head(filling: false)
        return wait_ready if not_ready?

        reduce_now

        @filling = filling
        @hunted = true
        @containers = nil
        @healed_first = false
        @sold = false
        Events.emit(:bounty_hunt, profile: @policy.default_profile, creature: nil, only: false, area: nil, filling: true)
        @hooks[:switch].call(@policy.default_profile, creature: nil, only: false, bandits: false, area: nil, track: nil, wander_wait: nil)
        @phase = :hunt
        Actions::Result.new(status: :success, reason: :fill_head)
      end

      # One guild call, then the phase it leads to. A guild that cannot be
      # dealt with stops the script with the reason.
      def town(kind)
        yield
        @phase = case kind
                 when :turn_in then :reduce
                 when :failure then @policy.basic ? :bank : :next_task
                 when :get
                   after = @after_get || :check
                   @after_get = nil
                   @got_next ? :finish : after
                 else :check
                 end
        Actions::Result.new(status: :success, reason: kind)
      rescue ::EO::Guild::Error => e
        guild_error(kind, e.message)
      end

      # Right before the turn-in, planar and order when they are not up
      # (once per turn-in); then the turn-in, once the head is not over its
      # cap. Over it, the wait is at home (the resting room), wherever the
      # task ended: an herb task ends at the herbalist.
      def turn_in
        unless @prepped
          @prepped = true
          rubbed = @guild.before_turn_in(@policy)
          Events.emit(:bounty_brooch, rubbed: rubbed) unless rubbed.empty?
        end
        reduce_now if @guild.over_cap?
        if @guild.over_cap?
          notice('field experience over the cap')
          unless @capped_home
            @capped_home = true
            @hooks[:home]&.call
          end
          sleep 1
          return nil
        end
        @prepped = false
        @capped_home = false
        town(:turn_in) { @guild.turn_in }
      end

      # After the turn-in the reducer is owed, not spent: the rest at home
      # absorbs at a full head, so the reducer waits for the next hunt to
      # start (or a turn-in over the cap) and throws away less.
      def reduce(_world)
        @hunted = false
        @reduce_owed = true unless @policy.chain_reducers.empty?
        @phase = @policy.basic ? :bank : :next_task
        Actions::Result.new(status: :success, reason: :reduce)
      end

      # The owed reducer, once: one reducer when over the cap (saturated),
      # so the hunt starting gains experience instead of hunting into a
      # saturated head. No window: what absorbs during the hunt is too late.
      def reduce_now
        return unless @reduce_owed

        @reduce_owed = false
        seen = @guild.chain_reading(window: nil)
        used = @guild.reduce(@policy, window: nil)
        Events.emit(:bounty_reduced, reducer: used, brooch: @guild.brooch_said, **seen)
      end

      # Still at the guild after the turn-in: the next task while there, if
      # the cooldown allows; then home for the healing and the rest.
      def next_task(world)
        if world.me.cooldown_time_left('Next Bounty').positive?
          @phase = :home
          return nil
        end
        @after_get = :home
        @phase = :get
        nil
      end

      # One step of an herb task per tick, so Survival, Cleanse and Flee
      # keep their turns: into the next room (FORAGE SENSE says whether it
      # has slots), one FORAGE, and on when the room is dry or the creatures
      # say run. Hurt, home by Rest to heal and back. ebounty forage_bounty
      # by way of libeo's steps.
      def forage(world)
        @plan ||= begin
          @room_at = 0
          @room = nil
          @creatures = []
          @options = EO::Guild::Forage::Policy.new(options: @policy.forage_options, skip_healing: @policy.skip_healing)
          @guild.forage_plan(@task)
        end
        return forage_over(:done) if @guild.forage_held(@plan) >= @plan[:needed]

        if @guild.forage_hurt?(@options)
          leave_forage_room
          @forage_back = @room_at
          return rest_home('hurt while foraging', then_phase: :forage_heal)
        end
        @room = nil if @room && world.room.id.to_i != @room.to_i # Flee moved us
        return enter_forage_room if @room.nil?

        case @guild.forage_step(@plan, @options, @creatures)
        when :found
          Events.emit(:bounty_foraged, held: @guild.forage_held(@plan), needed: @plan[:needed], item: @plan[:item])
          @slots -= 1 if @slots
          room_dry if @slots&.zero? && @guild.forage_held(@plan) < @plan[:needed]
        when :not_here then next_forage_room
        when :picked_over then room_dry
        end
        next_forage_room if @room && (@guild.forage_run?(@options) || hostile?(world))
        Actions::Result.new(status: :success, reason: :forage)
      rescue ::EO::Guild::Error => e
        guild_error(:forage, e.message)
      end

      # @return [Boolean] something to fight in the room
      def hostile?(world) = !Array(world.room.targets).empty?

      # @return [Boolean] a creature here the hunt will fight
      def fights?(world) = hostile?(world) && @hooks[:fights]&.call(world) ? true : false

      def enter_forage_room
        room = @plan[:rooms][@room_at]
        return forage_over(:short) if room.nil?

        entered = @guild.forage_enter(room, @options)
        @slots = @guild.forage_slots
        case entered
        when :ready then @room = room
        when :empty
          if @guild.forage_evoke?(@options)
            @room = room
            @slots = EO::Engine::Objective::Bounty::FORAGE_SLOTS
          else
            @room_at += 1
          end
        else @room_at += 1
        end
        Events.emit(:bounty_forage_room, room: room, entered: entered) unless entered == :ready
        Actions::Result.new(status: :success, reason: :forage_room)
      end

      # Every slot here is taken: 604's evoke fills all five again (only
      # here, where the room is truly empty), else the next room.
      def room_dry
        if @guild.forage_evoke?(@options)
          @slots = EO::Engine::Objective::Bounty::FORAGE_SLOTS
        else
          next_forage_room
        end
      end

      def leave_forage_room
        @guild.forage_leave(@options) if @room
        @room = nil
      end

      def next_forage_room
        leave_forage_room
        @room_at += 1
      end

      # Enough foraged, or every room tried.
      def forage_over(how)
        leave_forage_room
        @guild.forage_finish(@options)
        @short = how == :short
        Events.emit(:bounty_forage_short, held: @guild.forage_held(@plan), needed: @plan[:needed]) if @short
        @phase = :forage_done
        nil
      end

      # Enough, and the head wants filling: hunt the default profile from
      # here, then home with the herbs. Otherwise home by Rest (the fog out
      # of a hunting area), then the herbalist. Short of the count, the
      # herbs held go in and the rooms get time to recover.
      def forage_done
        return fill_head(filling: true) if !@short && @policy.fill_head && @policy.default_profile && @guild.mind_percent < 95

        rest_home(@short ? 'every forage room tried' : 'herbs gathered', then_phase: :give_herbs)
      end

      def give_herbs
        @guild.give_herbs(@plan) if @plan
        @plan = nil
        if @short
          @short = false
          @forage_at = @clock.now + EO::Engine::Objective::Bounty::FORAGE_RECOVERY
          @hooks[:home]&.call
          @phase = :forage_wait
        else
          @phase = :check
        end
        Actions::Result.new(status: :success, reason: :give_herbs)
      rescue ::EO::Guild::Error => e
        guild_error(:give_herbs, e.message)
      end

      # Home by Rest, which fogs out of a hunting area: Rest takes control
      # until it is resting there, then +then_phase+.
      def rest_home(reason, then_phase:)
        @after_rest = then_phase
        rest = @hooks[:rest].call
        if rest.respond_to?(:request_return!)
          rest.request_return!(reason) unless rest.resting?
          @phase = :rest_home
        else
          @hooks[:home]&.call
          @phase = then_phase
        end
        nil
      end

      # Why a hunt cannot start now, by Rest's own test (mana, spirit,
      # stamina, wounds, the scripts it waits on: ebounty should_hunt?),
      # nil when it can. Without the hook, always ready.
      def not_ready?
        @not_ready = @hooks[:ready]&.call
        !@not_ready.nil?
      end

      # Not fit to hunt: home, and the check again every few seconds until
      # Rest's test passes; then the task is looked at afresh.
      def wait_ready
        unless @phase == :wait_ready
          @phase = :wait_ready
          @hooks[:home]&.call
          return nil
        end
        if not_ready?
          notice("not hunting yet: #{@not_ready}")
          sleep 1
        else
          @phase = :check
        end
        nil
      end

      # The child is here: walked to a guard one room a tick, so Survival,
      # Cleanse and Flee keep their turns. A garrote heals first, then the
      # walk goes on from the room it was in. Delivered or failed, the task
      # is looked at afresh (the guard's turn-in, or a failure).
      def rescue_child
        unless @walk
          @walk = @guild.rescue_walk(@policy, Array(@hooks[:untargetable]&.call))
          Events.emit(:bounty_rescue)
        end
        if @guild.garroted? && !@policy.skip_healing
          @rescue_room = @guild.room_id
          return run_script(@policy.healing_script, nil, next_phase: :rescue_back)
        end
        result = @guild.rescue_step(@walk)
        Events.emit(:bounty_rescue_step, result: result) unless result == :waiting
        if %i[delivered failed].include?(result)
          @guild.rescue_finish(@walk)
          @walk = nil
          # the rescue's hunt ended when the child turned up, not on a full
          # head: the turn-in may want the head filled first (fill_head)
          @hunted = false
          @phase = :check
        end
        Actions::Result.new(status: :success, reason: :rescue)
      rescue ::EO::Guild::Error => e
        @guild.rescue_finish(@walk) if @walk
        @walk = nil
        guild_error(:rescue, e.message)
      end

      # Healed of the garrote: back to where the walk was, and on.
      def rescue_back
        @guild.go(@rescue_room) if @rescue_room
        @phase = :rescue
        nil
      end

      # Healed at home: back to the room that was being foraged.
      def forage_back
        room = @plan && @plan[:rooms][@forage_back.to_i]
        @guild.go(room) if room
        @phase = :forage
        nil
      end

      def forage_wait
        if @clock.now >= @forage_at
          @phase = :check
          return nil
        end
        notice('the herb rooms are recovering')
        sleep 1
        nil
      end

      # Back to the resting room before healing: not at the guild.
      # After the guild: a Rest that was taken over on its way home finishes
      # the trip and its resting scripts (healing, selling, spells), and
      # the cycle checks again once it rests. Otherwise a plain walk home,
      # then the cycle's own heal, sell and bank.
      def home
        rest = @hooks[:rest].call
        if rest.respond_to?(:phase) && TOWN_LEG.include?(rest.phase)
          @after_rest = :check
          @phase = :rest_home
          return nil
        end
        @hooks[:home]&.call
        @phase = :heal
        Actions::Result.new(status: :success, reason: :home)
      end

      # A skin, gem or herb task is finished at the shop: sell first, then
      # the turn-in. The later sell is skipped.
      def shop
        @sold = true
        run_script(@policy.selling_script, 'sell', next_phase: :check)
      end

      # The guards; an heirloom the task wants back and that is not found
      # is handed back when the policy says so.
      def guard
        case @guild.guard(@task, containers)
        when :changed
          @phase = :check
          Actions::Result.new(status: :success, reason: :guard)
        when :heirloom_missing
          return guild_error(:guard, 'the heirloom is not in any container') unless @policy.remove_heirloom

          @phase = :remove
          Actions::Result.new(status: :failed, reason: :heirloom_missing)
        else guild_error(:guard, 'no guard had anything for us')
        end
      rescue ::EO::Guild::Error => e
        guild_error(:guard, e.message)
      end

      def guild_error(kind, message)
        Events.emit(:bounty_error, reason: "#{kind}: #{message}")
        @hooks[:stop].call(:guild)
        Actions::Result.new(status: :failed, reason: kind, fatal: true)
      end

      # Rest has us home and resting: the phase after is ours again.
      def resting_home?
        rest = @hooks[:rest].call
        !rest.respond_to?(:phase) || rest.phase == :resting
      end

      # The containers worn, read once per hunt.
      def containers = @containers ||= @guild.containers

      def done?(task)
        # the head-fill after a forage: the herbs are not handed in yet, so
        # a full head is the whole of it
        return @guild.mind_percent >= 100 if @filling

        unless @rule
          @rule = @policy.rule(task)
          @rule.tally&.install
        end
        @guild.complete?(@rule, bandit: task&.bandit? ? true : false, containers: containers)
      end

      # The creature's profile, its targets narrowed, the task's area for
      # a bandit task, Ranger tracking. ebounty go_hunting, switch_profile.
      def start_hunt
        return wait_ready if not_ready?

        reduce_now

        @bandits = @task.bandit?
        creature = @bandits ? 'bandits' : @task.requirements[:creature].to_s
        found = @policy.profile_for(creature)
        found ||= [@policy.default_profile, false] if @policy.keep_hunting && @policy.default_profile
        if found.nil?
          Events.emit(:bounty_error, reason: "no profile for #{creature}")
          @hooks[:stop].call(:no_profile)
          return nil
        end
        profile, only = found
        area = nil
        if @bandits
          begin
            area = @guild.area(@task.requirements[:area], avoid: @policy.bad_rooms)
          rescue ::EO::Guild::Error => e
            return guild_error(:area, e.message)
          end
        end
        @hunted = true
        @containers = nil
        @finished = false
        @healed_first = false
        @sold = false
        @group&.reset_bounty!
        if @policy.chain_elemental && (@task.type == :gem || @task.type == :heirloom) && (rubbed = @guild.elemental) && rubbed != :none
          Events.emit(:bounty_brooch, rubbed: { element: rubbed })
        end
        Events.emit(:bounty_hunt, profile: profile, creature: creature, only: only, area: area&.rooms&.size)
        @hooks[:switch].call(profile, creature: creature, only: only, bandits: @bandits, area: area,
                                      track: @policy.ranger_track && !@bandits ? creature.split.last : nil, wander_wait: @policy.wander_wait)
        @phase = :hunt
        Actions::Result.new(status: :success, reason: :hunting)
      end

      # Control is ours again after a hunt.
      def hunt_over
        if EO::Engine::Objective::Bounty::Predicates.stage(@guild.task) == :rescue || @task&.type == :rescue && done?(@guild.task)
          @phase = :rescue
          return nil
        end
        if @filling
          @filling = false
          @phase = :give_herbs
          return nil
        end
        @phase = EO::Engine::Objective::Bounty::Predicates.stage(@guild.task) == :none ? :check : :turn_in_wait
        nil
      end

      # Where a finished hunt goes next: straight to the turn-in (the guard
      # or the taskmaster), healing first only when dying; a skin or gem
      # count to the shop first, which finishes it. The healing, selling
      # and banking come after, from home. ebounty bounty_complete,
      # skin_bounty, gem_bounty.
      def turn_in_wait(_world)
        task = @guild.task
        stage = EO::Engine::Objective::Bounty::Predicates.stage(task)
        if %i[turn_in guard].include?(stage) && !@healed_first && !@policy.skip_healing && @guild.dying?(@policy.heal_first_health)
          @healed_first = true
          @phase = :heal_first
          return nil
        end
        @phase = case stage
                 when :turn_in then :turn_in
                 when :failed then :failure
                 when :guard then :guard
                 when :hunt then %i[skin gem].include?(task.type) ? :shop : :check
                 else :check
                 end
        nil
      end

      # Heal when hurt, then sell.
      def heal(world)
        return run_script(@policy.healing_script, nil, next_phase: :sell) if !@policy.skip_healing && world.me.hurt?

        @phase = :sell
        nil
      end

      # Sell, unless the shop step already did.
      def sell
        return run_script(@policy.selling_script, 'sell', next_phase: :bank) unless @sold

        @phase = :bank
        nil
      end

      def run_script(name, args, next_phase:)
        @script = name.to_s.split(/\s+/).first
        @after_script = next_phase
        @scripts.start(@script, args)
        Events.emit(:bounty_script, script: @script, args: args)
        @phase = :script
        Actions::Result.new(status: :success)
      end

      def wait_script
        return nil if @scripts.running?(@script)

        @phase = @after_script
        nil
      end

      def bank
        @guild.bank(@policy.keep_silver)
        @phase = @policy.once_and_done ? :finish : :check
        Actions::Result.new(status: :success, reason: :bank)
      end

      # With keep_hunting, hunt the default profile through the cooldown;
      # else hold. ebounty should_hunt?, wait_for_bounty.
      def wait_cooldown(world)
        left = world.me.cooldown_time_left('Next Bounty')
        if left <= 0
          @went_home = false
          @phase = :check
          return nil
        end
        if @policy.keep_hunting && @policy.default_profile
          @keep_hunting = true
          @hooks[:switch].call(@policy.default_profile, creature: nil, only: false, bandits: false, area: nil, track: nil, wander_wait: nil)
          @phase = :hunt
          return Actions::Result.new(status: :success, reason: :keep_hunting)
        end
        # the wait is at home, where resting does some good: a plain walk,
        # not Rest's return from a hunt (no fog, no resting scripts), and
        # nothing at all when already there
        unless @went_home
          @went_home = true
          @hooks[:home]&.call
        end
        notice(format('next bounty in %d minutes', left.ceil))
        sleep 1
        nil
      end

      # once_and_done, and new_bounty_on_exit's task taken first.
      def finish(world)
        if @policy.new_bounty_on_exit && !@got_next
          if world.me.cooldown_time_left('Next Bounty').positive?
            sleep 1
            return nil
          end
          @got_next = true
          @phase = :get
          return nil
        end
        @hooks[:stop].call(:once_and_done)
        nil
      end

      # A waiting reason, said at most once a minute.
      def notice(reason)
        return if @noticed_at && @clock.now - @noticed_at <= 60

        @noticed_at = @clock.now
        Events.emit(:bounty_waiting, reason: reason)
      end
    end
  end
end
