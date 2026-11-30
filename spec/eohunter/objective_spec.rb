# frozen_string_literal: true

require 'ostruct'
require_relative 'engine_helper'

%w[guild/tables guild/policy guild/location guild/completion guild/forage].each do |part|
  load File.join(LIBEO_DIR, 'scripts', 'eo', "#{part}.rb")
end
load File.expand_path('../../scripts/eohunter/objective.rb', __dir__)

# Lich's Bounty::Task, the parts the cycle reads.
BountyTask = Struct.new(:type, :requirements, :town) do
  def bandit? = type.to_s.start_with?('bandit')
end

# The game side of the bounty cycle, recording what was asked of it.
class FakeGuild
  attr_accessor :task, :reject, :complete, :guard_outcome, :raise_on, :over_cap, :rubs, :reducer, :elemental_rub, :mind, :dying
  attr_reader :calls

  def initialize
    @calls = []
    @complete = false
    @guard_outcome = :changed
  end

  def reject?(_task, _policy) = @reject

  %i[get remove turn_in failure assignment].each do |kind|
    define_method(kind) do |*args|
      @calls << [kind, *args.reject { |a| a.is_a?(EO::Guild::TaskPolicy) }]
      raise EO::Guild::Error, 'the bounty did not change' if @raise_on == kind
    end
  end

  def guard(_task, _containers)
    @calls << [:guard]
    @guard_outcome
  end

  def area(name, avoid:)
    @calls << [:area, name, avoid]
    EO::Guild::Location::Area.new(rooms: [1, 2], start: 1, boundaries: ['3'])
  end

  def containers = []
  def complete?(_rule, **) = @complete
  def bank(keep) = @calls << [:bank, keep]
  def over_cap? = @over_cap ? true : false
  def mind_percent = @mind || 100.0

  # Foraging: a script of FORAGE answers, rooms by FORAGE SENSE, the herbs held.
  attr_accessor :forage_answers, :room_states, :held, :hurt, :gave_task, :slots, :evokes

  def forage_plan(task)
    @calls << [:forage_plan, task.requirements[:herb]]
    { item: task.requirements[:herb], herb: task.requirements[:herb], needed: task.requirements[:number].to_i, rooms: [1, 2], town: 'X' }
  end

  def forage_held(_plan) = @held.to_i

  def forage_enter(room, _options)
    @calls << [:enter, room]
    @here = room
    (@room_states || {}).fetch(room, :ready)
  end

  def forage_step(_plan, _options, _creatures)
    answer = (@forage_answers || []).shift || :found
    @held = @held.to_i + 1 if answer == :found
    answer
  end

  def forage_leave(_options) = @calls << [:leave]
  def forage_finish(_options) = nil
  def forage_hurt?(_options) = @hurt ? true : false
  def forage_run?(_options) = false
  def forage_slots = @slots

  def forage_evoke?(_options)
    return false if @evokes.to_i.zero?

    @calls << [:evoke]
    @evokes -= 1
    true
  end

  def go(room) = @calls << [:go, room]
  attr_reader :here

  attr_accessor :after_rescue, :walk_steps, :garrote

  def rescue_walk(_policy, untargetable)
    @calls << [:rescue_walk, untargetable]
    :walk
  end

  def rescue_step(_walk)
    step = (@walk_steps ||= [:delivered]).shift || :delivered
    @task = @after_rescue if step == :delivered && @after_rescue
    step
  end

  def rescue_finish(_walk) = @calls << [:rescue_finish]
  def garroted? = @garrote ? true : false
  def room_id = 99

  def give_herbs(_plan)
    @calls << [:give_herbs]
    @task = @gave_task if @gave_task
  end

  def dying?(_below) = @dying ? true : false

  def before_turn_in(_policy)
    @calls << [:before_turn_in]
    @rubs || {}
  end

  attr_reader :windows

  def reduce(_policy, window:)
    (@windows ||= []) << window
    @calls << [:reduce]
    @reducer
  end

  def chain_reading(window:) = { window: window }
  def brooch_said = nil

  def elemental
    @calls << [:elemental]
    @elemental_rub
  end
end

RSpec.describe EO::Engine::Behaviors::Bounty do
  let(:guild) { FakeGuild.new }
  let(:cooldown) { [0.0] }
  let(:me) do
    m = OpenStruct.new(saturated?: false, hurt?: false)
    left = cooldown
    m.define_singleton_method(:cooldown_time_left) { |_name| left.first }
    m
  end
  let(:world) { OpenStruct.new(me: me) }
  let(:rest) { OpenStruct.new(phase: :hunting, resting?: false) }
  let(:stops) { [] }
  let(:switches) { [] }
  let(:scripts) do
    Class.new do
      attr_reader :started

      def initialize = @started = []
      def start(name, args) = @started << [name, args]
      def running?(_name) = false
    end.new
  end
  let(:profiles) { { 'a' => { names: 'troll king', profile: 'trolls', kill: true } } }
  let(:policy) do
    EO::Engine::Objective::Bounty::Policy.new(types: %w[culling kill_bandits skinning gem_collecting], profiles: profiles,
                                              bandits_profile: 'bandits')
  end
  let(:bounty) do
    described_class.new(policy: policy, guild: guild, scripts: scripts,
                        hooks: { switch: ->(profile, **opts) { switches << [profile, opts] },
                                 rest: -> { rest }, stop: ->(reason) { stops << reason } })
  end

  def stage(task) = EO::Engine::Objective::Bounty::Predicates.stage(task)

  describe 'Predicates.stage' do
    it 'reads the Lich task types' do
      expect(stage(nil)).to eq(:none)
      expect(stage(BountyTask.new(:taskmaster, {}))).to eq(:turn_in)
      expect(stage(BountyTask.new(:heirloom_found, {}))).to eq(:guard)
      expect(stage(BountyTask.new(:creature_assignment, {}))).to eq(:guard)
      expect(stage(BountyTask.new(:skin_assignment, {}))).to eq(:furrier)
      expect(stage(BountyTask.new(:gem_assignment, {}))).to eq(:jeweler)
      expect(stage(BountyTask.new(:dangerous_spawned, {}))).to eq(:hunt)
      expect(stage(BountyTask.new(:gem, {}))).to eq(:hunt)
    end

    it 'hunts an heirloom to loot and not one to search for' do
      expect(stage(BountyTask.new(:heirloom, { action: 'loot' }))).to eq(:hunt)
      expect(stage(BountyTask.new(:heirloom, { action: 'search' }))).to eq(:other)
    end

    it 'forages an herb task, after the herbalist for the assignment' do
      expect(stage(BountyTask.new(:herb, {}))).to eq(:forage)
      expect(stage(BountyTask.new(:herb_assignment, {}))).to eq(:herbalist)
    end

    it 'hunts a rescue, asks the guard for one, and rescues a found child' do
      expect(stage(BountyTask.new(:rescue, {}))).to eq(:hunt)
      expect(stage(BountyTask.new(:rescue_assignment, {}))).to eq(:guard)
      expect(stage(BountyTask.new(:rescue_spawned, {}))).to eq(:rescue)
    end

    it 'leaves escort tasks to others' do
      expect(stage(BountyTask.new(:escort, {}))).to eq(:other)
    end
  end

  describe 'hunt_profile' do
    def hunt(raw, **task) = EO::Engine::Objective::Bounty.hunt_profile(raw, **task)

    let(:raw) { { 'targets' => 'troll king(b), kobold, fire guardian(c)', 'hunting_room_id' => '100' } }

    it 'narrows the targets to the creature' do
      expect(hunt(raw, creature: 'troll king', only: true)['targets']).to eq('troll king(b)')
    end

    it 'hunts the creature alone when the profile does not name it' do
      expect(hunt(raw, creature: 'black bear', only: true)['targets']).to eq('bear')
    end

    it 'adds the creature to the targets when not narrowing' do
      expect(hunt(raw, creature: 'black bear')['targets']).to eq('troll king(b),kobold,fire guardian(c),bear')
      expect(hunt(raw, creature: 'kobold')['targets']).to eq(raw['targets'])
    end

    it 'hunts a bandit task in its area' do
      area = EO::Guild::Location::Area.new(rooms: [5, 6], start: 5, boundaries: %w[7 8])
      out = hunt(raw, creature: 'bandits', area: area, wander_wait: 1.5)
      expect(out).to include('targets' => raw['targets'], 'hunting_room_id' => '5', 'rallypoint_room_ids' => '5',
                             'hunting_boundaries' => '7,8', 'wander_wait' => 1.5)
    end

    it 'leaves the raw settings alone' do
      hunt(raw, creature: 'troll king', only: true)
      expect(raw['targets']).to eq('troll king(b), kobold, fire guardian(c)')
    end

    it 'reads back through Profile' do
      profile = EO::Engine::Profile.new(hunt(raw, creature: 'troll king', only: true))
      expect(profile['targets']).to eq('troll king' => 'b')
    end
  end

  describe 'Policy#rule' do
    it 'waits for the fried mind only under exp_pause' do
      policy.fried = 90
      expect(policy.rule(nil).instance_variable_get(:@mind_needed)).to eq(100)
      policy.exp_pause = true
      expect(policy.rule(nil).instance_variable_get(:@mind_needed)).to eq(90)
      expect(policy.rule(nil).instance_variable_get(:@count_mind)).to eq(90)
    end
  end

  describe 'the cycle' do
    it 'gets a task when there is none and no cooldown' do
      bounty.tick(world)
      expect(bounty.phase).to eq(:get)
      bounty.tick(world)
      expect(guild.calls).to eq([[:get]])
      expect(bounty.phase).to eq(:check)
    end

    it 'waits out the cooldown' do
      cooldown[0] = 5.0
      bounty.tick(world)
      expect(bounty.phase).to eq(:wait_cooldown)
    end

    it 'walks home once to wait out the cooldown, without Rest' do
      homes = []
      bounty.instance_variable_get(:@hooks)[:home] = -> { homes << :home }
      allow(bounty).to receive(:sleep)
      cooldown[0] = 3.0
      bounty.tick(world)
      expect(bounty.wants_control?(world)).to be(true)
      3.times { bounty.tick(world) }
      expect(homes).to eq([:home])
      cooldown[0] = 0.0
      bounty.tick(world)
      expect(bounty.phase).to eq(:check)
    end

    it 'reduces at the hunt start whenever the head is over the cap' do
      policy.chain_reducers = %w[longterm]
      guild.task = BountyTask.new(:taskmaster, {})
      4.times { bounty.tick(world) } # check, to the turn-in, turn in, reduce owed
      guild.task = BountyTask.new(:cull, { creature: 'troll king' })
      cooldown[0] = 2.0
      bounty.instance_variable_set(:@phase, :check)
      bounty.tick(world) # the hunt starts
      expect(guild.windows).to eq([nil])
    end

    it 'hunts through the cooldown with keep_hunting rather than going home' do
      policy.keep_hunting = true
      policy.default_profile = 'trolls'
      cooldown[0] = 3.0
      bounty.tick(world)
      expect(bounty.wants_control?(world)).to be(true)
      bounty.tick(world)
      expect(switches.first[0]).to eq('trolls')
    end

    it 'hands back a task the policy rejects' do
      guild.task = BountyTask.new(:cull, { creature: 'kobold' })
      guild.reject = 'Kobold is in the excluded list'
      bounty.tick(world)
      expect(bounty.phase).to eq(:remove)
      bounty.tick(world)
      expect(guild.calls).to eq([[:remove]])
    end

    it 'asks the furrier of the task town for a skin assignment' do
      guild.task = BountyTask.new(:skin_assignment, {}, 'Icemule Trace')
      2.times { bounty.tick(world) }
      expect(guild.calls).to eq([[:assignment, :furrier, guild.task]])
    end

    it 'waits at home until Rest would hunt, then starts the hunt' do
      homes = []
      reason = ['out of mana.']
      hooks = bounty.instance_variable_get(:@hooks)
      hooks[:home] = -> { homes << :home }
      hooks[:ready] = -> { reason.first }
      allow(bounty).to receive(:sleep)
      guild.task = BountyTask.new(:cull, { creature: 'troll king' })
      2.times { bounty.tick(world) }
      expect(bounty.phase).to eq(:wait_ready)
      expect(homes).to eq([:home])
      expect(switches).to be_empty
      reason[0] = nil
      2.times { bounty.tick(world) }
      expect(bounty.phase).to eq(:hunt)
      expect(switches.first[0]).to eq('trolls')
    end

    it 'rescues the child at once when it is found, without resting first' do
      reasons = []
      rest.define_singleton_method(:rest!) { |reason| reasons << reason }
      guild.task = BountyTask.new(:rescue, { creature: 'troll king' })
      bounty.tick(world)
      expect(bounty.phase).to eq(:hunt)
      expect(bounty.wants_control?(world)).to be(false)
      guild.task = BountyTask.new(:rescue_spawned, {})
      expect(bounty.wants_control?(world)).to be(true)
      expect(reasons).to be_empty
      guild.after_rescue = BountyTask.new(:guard, {})
      guild.walk_steps = %i[moved waiting moved delivered]
      bounty.tick(world) # the hunt is over
      3.times { bounty.tick(world) } # a room, waiting for the child, a room
      expect(bounty.phase).to eq(:rescue)
      bounty.tick(world) # handed over
      expect(guild.calls).to include([:rescue_walk, []], [:rescue_finish])
      expect(bounty.phase).to eq(:check)
    end

    it 'fills the head after delivering the child, before the turn-in' do
      policy.fill_head = true
      policy.default_profile = 'atoll'
      guild.mind = 60.0
      guild.task = BountyTask.new(:rescue, { creature: 'troll king' })
      bounty.tick(world) # the rescue hunt
      guild.task = BountyTask.new(:rescue_spawned, {})
      guild.after_rescue = BountyTask.new(:taskmaster, {})
      2.times { bounty.tick(world) } # the hunt is over; handed over
      bounty.tick(world) # check: the turn-in, head not full
      expect(bounty.phase).to eq(:hunt)
      expect(switches.last[0]).to eq('atoll')
    end

    it 'heals a garrote on the child walk, then goes back and walks on' do
      guild.task = BountyTask.new(:rescue_spawned, {})
      guild.garrote = true
      2.times { bounty.tick(world) } # check; the garrote
      expect(scripts.started).to eq([['eherbs', nil]])
      guild.garrote = false
      2.times { bounty.tick(world) } # the script ends; back
      expect(guild.calls).to include([:go, 99])
      expect(bounty.phase).to eq(:rescue)
    end

    it 'switches to the creature profile and hunts' do
      guild.task = BountyTask.new(:cull, { creature: 'troll king' })
      bounty.tick(world)
      expect(bounty.phase).to eq(:hunt)
      expect(switches.first[0]).to eq('trolls')
      expect(switches.first[1]).to include(creature: 'troll king', only: true, bandits: false)
    end

    it 'resolves the area for a bandit task, leaving out the bad rooms' do
      policy.bad_rooms = [9]
      guild.task = BountyTask.new(:bandit, { area: 'the Graendlor Pasture' })
      bounty.tick(world)
      expect(guild.calls).to eq([[:area, 'the Graendlor Pasture', [9]]])
      expect(switches.first[0]).to eq('bandits')
      expect(switches.first[1][:area].rooms).to eq([1, 2])
    end

    it 'stops with no profile for the creature' do
      guild.task = BountyTask.new(:cull, { creature: 'kobold' })
      bounty.tick(world)
      expect(stops).to eq([:no_profile])
    end

    describe 'an herb task' do
      let(:herb) { BountyTask.new(:herb, { herb: 'acantha leaf', number: 2, area: 'the Black Weald' }) }
      let(:returns) { [] }

      before do
        spec = self
        rest.define_singleton_method(:request_return!) { |reason| spec.returns << reason; self.phase = :leave }
        rest.define_singleton_method(:resting?) { phase != :hunting }
        guild.task = herb
        world.room = OpenStruct.new(id: 0)
        allow(guild).to receive(:forage_enter).and_wrap_original do |m, room, opts|
          world.room = OpenStruct.new(id: room)
          m.call(room, opts)
        end
      end

      it 'forages one step a tick, then goes home by Rest and gives the herbs' do
        bounty.tick(world) # check
        bounty.tick(world) # into the first room
        expect(guild.calls).to include([:enter, 1])
        2.times { bounty.tick(world) } # two finds
        bounty.tick(world) # enough
        expect(bounty.phase).to eq(:forage_done)
        bounty.tick(world)
        expect(returns).to eq(['herbs gathered'])
        expect(bounty.wants_control?(world)).to be(false)
        rest.phase = :resting
        expect(bounty.wants_control?(world)).to be(true)
        guild.gave_task = BountyTask.new(:taskmaster, {})
        2.times { bounty.tick(world) }
        expect(guild.calls.last).to eq([:give_herbs])
        bounty.tick(world)
        expect(bounty.phase).to eq(:turn_in_wait)
      end

      it 'lets the hunt fight a creature in the forage room, then forages on' do
        bounty = described_class.new(policy: policy, guild: guild, scripts: scripts,
                                     hooks: { switch: ->(*, **) {}, rest: -> { rest }, stop: ->(r) { stops << r },
                                              fights: ->(_w) { true } })
        2.times { bounty.tick(world) } # check, into the first room
        world.room = OpenStruct.new(id: 1, targets: [:troll])
        expect(bounty.wants_control?(world)).to be(false)
        world.room = OpenStruct.new(id: 1, targets: [])
        expect(bounty.wants_control?(world)).to be(true)
      end

      it 'leaves the forage room for a creature the hunt will not fight' do
        2.times { bounty.tick(world) } # check, into the first room
        world.room = OpenStruct.new(id: 1, targets: [:troll])
        expect(bounty.wants_control?(world)).to be(true)
        bounty.tick(world)
        expect(guild.calls).to include([:leave])
      end

      it 'moves on from a room that has nothing left' do
        guild.forage_answers = [:picked_over]
        3.times { bounty.tick(world) } # check, room 1, picked over
        bounty.tick(world)
        expect(guild.calls).to include([:enter, 2])
      end

      it 'counts down the slots FORAGE SENSE read and moves on at none, without a wasted FORAGE' do
        herb.requirements[:number] = 7
        guild.slots = 2
        4.times { bounty.tick(world) } # check, room 1, two finds
        bounty.tick(world)
        expect(guild.calls.select { |c| c[0] == :enter }).to eq([[:enter, 1], [:enter, 2]])
      end

      it 'evokes 604 the moment the counted slots run out' do
        herb.requirements[:number] = 7
        guild.slots = 1
        guild.evokes = 1
        3.times { bounty.tick(world) } # check, room 1, one find
        expect(guild.calls).to include([:evoke])
        bounty.tick(world)
        expect(guild.calls.select { |c| c[0] == :enter }).to eq([[:enter, 1]])
      end

      it 'skips a room FORAGE SENSE says is empty' do
        guild.room_states = { 1 => :empty }
        3.times { bounty.tick(world) }
        expect(guild.calls.select { |c| c[0] == :enter }).to eq([[:enter, 1], [:enter, 2]])
      end

      it 'goes home by Rest to heal, then back to the room' do
        2.times { bounty.tick(world) } # check, room 1
        guild.hurt = true
        bounty.tick(world)
        expect(returns).to eq(['hurt while foraging'])
        rest.phase = :resting
        guild.hurt = false
        bounty.tick(world) # rest_home over
        bounty.tick(world) # the healing script
        expect(scripts.started).to eq([['eherbs', nil]])
        2.times { bounty.tick(world) } # it ends; back
        expect(guild.calls).to include([:go, 1])
        expect(bounty.phase).to eq(:forage)
      end

      it 'hunts the default profile for a full head before going home with the herbs' do
        policy.fill_head = true
        policy.default_profile = 'atoll'
        guild.mind = 50.0
        5.times { bounty.tick(world) } # check, room, two finds, enough
        bounty.tick(world)
        expect(switches.last[0]).to eq('atoll')
        expect(returns).to be_empty
        expect(bounty.wants_control?(world)).to be(false) # filling
        guild.mind = 100.0
        rest.phase = :resting
        expect(bounty.wants_control?(world)).to be(true)
        bounty.tick(world)
        expect(bounty.phase).to eq(:give_herbs)
      end

      it 'gives what it has and lets the rooms recover when every room is tried' do
        homes = []
        bounty.instance_variable_get(:@hooks)[:home] = -> { homes << :home }
        allow(bounty).to receive(:sleep)
        guild.forage_answers = %i[not_here not_here]
        8.times { bounty.tick(world) }
        rest.phase = :resting
        2.times { bounty.tick(world) }
        expect(guild.calls).to include([:give_herbs])
        expect(bounty.phase).to eq(:forage_wait)
      end
    end

    it 'stops on a task type it does not run' do
      guild.task = BountyTask.new(:escort, {})
      bounty.tick(world)
      expect(stops).to eq([:unsupported_bounty])
    end

    it 'stops with the reason when the guild cannot be dealt with' do
      guild.raise_on = :get
      bounty.tick(world)
      result = bounty.tick(world)
      expect(result.fatal).to be(true)
      expect(stops).to eq([:guild])
    end

    describe 'the hunt' do
      before do
        guild.task = BountyTask.new(:cull, { creature: 'troll king' })
        bounty.tick(world)
      end

      it 'keeps out of the way while the task is unfinished' do
        expect(bounty.wants_control?(world)).to be(false)
      end

      it 'takes control back once the task is complete and Rest has us resting' do
        guild.complete = true
        expect(bounty.wants_control?(world)).to be(false)
        rest.phase = :resting
        expect(bounty.wants_control?(world)).to be(true)
      end

      it 'sends Rest home once the task is done, whatever the profile rests at' do
        reasons = []
        rest.define_singleton_method(:rest!) { |reason| reasons << reason }
        expect(bounty.wants_control?(world)).to be(false)
        expect(reasons).to be_empty
        guild.complete = true
        bounty.wants_control?(world)
        bounty.wants_control?(world)
        expect(reasons).to eq(['bounty complete.'])
      end

      it 'clears the room before resting for a done task' do
        reasons = []
        rest.define_singleton_method(:rest!) { |reason| reasons << reason }
        bounty = described_class.new(policy: policy, guild: guild, scripts: scripts,
                                     hooks: { switch: ->(*, **) {}, rest: -> { rest }, stop: ->(r) { stops << r },
                                              fights: ->(_w) { true } })
        bounty.tick(world)
        guild.complete = true
        world.room = OpenStruct.new(id: 1, targets: [:troll])
        bounty.wants_control?(world)
        expect(reasons).to be_empty
        world.room = OpenStruct.new(id: 1, targets: [])
        bounty.wants_control?(world)
        expect(reasons).to eq(['bounty complete.'])
      end

      it 'still turns in when the mind has drained by the time Rest is home' do
        guild.complete = true
        bounty.wants_control?(world)
        guild.complete = false # absorbed below a full head on the way home
        rest.phase = :resting
        expect(bounty.wants_control?(world)).to be(true)
      end

      it 'takes over for the turn-in once Rest is out of the hunting area, before its walk home' do
        guild.complete = true
        rest.phase = :leave
        expect(bounty.wants_control?(world)).to be(false)
        rest.phase = :resting_room
        expect(bounty.wants_control?(world)).to be(true)
      end

      it 'lets Rest finish its trip home and resting scripts after the guild' do
        homes = []
        bounty.instance_variable_get(:@hooks)[:home] = -> { homes << :home }
        guild.task = BountyTask.new(:taskmaster, {})
        cooldown[0] = 4.0
        rest.phase = :resting_room
        6.times { bounty.tick(world) } # over, to the turn-in, turn in, reduce, no task yet, home
        expect(bounty.phase).to eq(:rest_home)
        expect(homes).to be_empty
        expect(bounty.wants_control?(world)).to be(false)
        rest.phase = :resting
        expect(bounty.wants_control?(world)).to be(true)
        bounty.tick(world)
        expect(bounty.phase).to eq(:check)
        expect(scripts.started).to be_empty
      end

      it 'reports the member state from the completion rule' do
        expect(bounty.state(world)).to eq(:hunting)
        guild.complete = true
        expect(bounty.state(world)).to eq(:complete)
      end

      it 'turns in, takes the next task, then goes home to heal, sell and bank' do
        homes = []
        bounty.instance_variable_get(:@hooks)[:home] = -> { homes << :home }
        guild.task = BountyTask.new(:taskmaster, {})
        bounty.tick(world) # the hunt is over
        bounty.tick(world) # to the turn-in
        expect(bounty.phase).to eq(:turn_in)
        3.times { bounty.tick(world) } # turn in, reduce, the next task
        expect(bounty.phase).to eq(:get)
        bounty.tick(world)
        expect(guild.calls).to eq([[:before_turn_in], [:turn_in], [:get]])
        expect(bounty.phase).to eq(:home)
        bounty.tick(world)
        expect(homes).to eq([:home])
        3.times { bounty.tick(world) } # heal, sell, the script ends
        expect(scripts.started).to eq([%w[eloot sell]])
        bounty.tick(world)
        expect(guild.calls.last).to eq([:bank, 0])
        expect(bounty.phase).to eq(:check)
      end

      it 'goes straight home after the turn-in while the cooldown runs' do
        guild.task = BountyTask.new(:taskmaster, {})
        cooldown[0] = 4.0
        5.times { bounty.tick(world) }
        expect(bounty.phase).to eq(:home)
        expect(guild.calls).not_to include([:get])
      end

      it 'heals before the turn-in only when dying' do
        guild.task = BountyTask.new(:taskmaster, {})
        guild.dying = true
        3.times { bounty.tick(world) }
        expect(bounty.phase).to eq(:script)
        expect(scripts.started).to eq([['eherbs', nil]])
        2.times { bounty.tick(world) } # the script ends, back to the turn-in
        expect(bounty.phase).to eq(:turn_in)
      end

      it 'rubs the brooch once, then waits while over the cap, then turns in' do
        guild.task = BountyTask.new(:taskmaster, {})
        guild.over_cap = true
        allow(bounty).to receive(:sleep)
        homes = []
        bounty.instance_variable_get(:@hooks)[:home] = -> { homes << :home }
        4.times { bounty.tick(world) }
        expect(bounty.phase).to eq(:turn_in)
        expect(guild.calls).to eq([[:before_turn_in]])
        expect(homes.size).to eq(1) # waits at home, walked there once
        guild.over_cap = false
        bounty.tick(world)
        expect(guild.calls).to eq([[:before_turn_in], [:turn_in]])
        expect(bounty.phase).to eq(:reduce)
      end

      it 'uses a reducer when the next hunt starts, not at the turn-in, and only when some are listed' do
        guild.task = BountyTask.new(:taskmaster, {})
        policy.chain_reducers = %w[longterm spirit]
        4.times { bounty.tick(world) }
        expect(guild.calls).not_to include([:reduce])
        expect(bounty.phase).to eq(:next_task)
        guild.task = BountyTask.new(:cull, { creature: 'troll king' })
        bounty.instance_variable_set(:@phase, :check)
        bounty.tick(world)
        expect(guild.calls.last).to eq([:reduce])
        bounty.instance_variable_set(:@phase, :check)
        bounty.tick(world)
        expect(guild.calls.count([:reduce])).to eq(1)
      end

      it 'uses the owed reducer at a turn-in that comes over the cap with no hunt between' do
        guild.task = BountyTask.new(:taskmaster, {})
        policy.chain_reducers = %w[longterm]
        4.times { bounty.tick(world) }
        guild.over_cap = true
        allow(bounty).to receive(:sleep)
        bounty.instance_variable_set(:@phase, :turn_in)
        bounty.tick(world)
        expect(guild.calls).to include([:reduce])
      end
    end

    it 'spends a chaos elemental roll when a gem task starts' do
      policy.chain_elemental = true
      policy.profiles['b'] = { names: 'gem hunter', profile: 'gems', kill: false }
      guild.task = BountyTask.new(:gem, { gem: 'blue sapphire', number: 3, creature: 'gem hunter' })
      bounty.tick(world)
      expect(guild.calls).to eq([[:elemental]])
      guild.task = BountyTask.new(:cull, { creature: 'troll king' })
      bounty.tick(world) # the hunt is over: back to check
      bounty.tick(world)
      expect(guild.calls).to eq([[:elemental]])
    end

    it 'takes a counted skin task to the shop, then turns it in, and does not sell twice' do
      guild.task = BountyTask.new(:skin, { skin: 'troll scalp', number: 3, creature: 'troll king' })
      cooldown[0] = 4.0
      4.times { bounty.tick(world) } # hunt, over, to the shop, sell
      expect(scripts.started).to eq([%w[eloot sell]])
      guild.task = BountyTask.new(:taskmaster, {})
      bounty.tick(world) # the script ends
      bounty.tick(world) # check
      expect(bounty.phase).to eq(:turn_in_wait)
      8.times { bounty.tick(world) } # turn in, reduce, home, heal, sell skipped, bank
      expect(scripts.started).to eq([%w[eloot sell]])
      expect(guild.calls).to include([:turn_in], [:bank, 0])
    end

    it 'fills the head with the default hunt when started with a task to turn in' do
      policy.fill_head = true
      policy.default_profile = 'atoll'
      guild.task = BountyTask.new(:taskmaster, {})
      guild.mind = 60.0
      bounty.tick(world)
      expect(bounty.phase).to eq(:hunt)
      expect(switches.first[0]).to eq('atoll')
    end

    it 'turns in at once with a full enough head, or after the first check' do
      policy.fill_head = true
      policy.default_profile = 'atoll'
      guild.task = BountyTask.new(:taskmaster, {})
      guild.mind = 96.0
      bounty.tick(world)
      expect(bounty.phase).to eq(:turn_in_wait)
      guild.mind = 10.0
      bounty.tick(world)
      expect(bounty.phase).to eq(:turn_in)
    end

    it 'hands back a missing heirloom when the policy says so' do
      policy.remove_heirloom = true
      guild.task = BountyTask.new(:heirloom_found, {})
      guild.guard_outcome = :heirloom_missing
      2.times { bounty.tick(world) }
      expect(bounty.phase).to eq(:remove)
    end
  end
end
