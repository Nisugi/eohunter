# frozen_string_literal: true

require 'ostruct'
require_relative 'engine_helper'

RSpec.describe EO::Engine::Survival::Predicates do
  def pc(noun, status)
    OpenStruct.new(id: noun, name: noun, noun: noun, status: status)
  end

  let(:me) { OpenStruct.new(dead?: false, standing?: true, muckled?: false, webbed?: false, sleeping?: false, stunned?: false) }
  let(:room) { OpenStruct.new(title: '[Kobold Village]', players: [], targets: []) }
  let(:world) { OpenStruct.new(me: me, room: room, group_nouns: ['Bob']) }
  let(:policy) { EO::Engine::Survival::Policy.new }

  def reason(**opts) = described_class.reason(world, policy, **opts)

  it 'is nil when all is well' do
    expect(reason).to be_nil
  end

  it 'ranks dead, trapped, deader, prone, pull' do
    room.players = [pc('Bob', 'lying down'), pc('Ann', 'dead')]
    expect(reason).to eq(:pull)
    me[:standing?] = false
    expect(reason).to eq(:prone)
    policy.deader = true
    expect(reason).to eq(:deader)
    room.title = '[The Belly of the Beast]'
    expect(reason).to eq(:trapped)
    me[:dead?] = true
    expect(reason).to eq(:dead)
  end

  it 'does not stand while resting or muckled' do
    me[:standing?] = false
    expect(reason(resting: true)).to be_nil
    me[:muckled?] = true
    expect(reason).to be_nil
  end

  it 'pulls anyone down while a creature is up with pull on, else only the group' do
    room.players = [pc('Ann', 'sitting'), pc('Bob', 'lying down')]
    expect(described_class.to_pull(world, policy).map(&:noun)).to eq(['Bob'])
    room.targets = [OpenStruct.new(type: 'aggressive npc')]
    expect(described_class.to_pull(world, policy).map(&:noun)).to eq(['Ann', 'Bob'])
    policy.pull = false
    expect(described_class.to_pull(world, policy).map(&:noun)).to eq(['Bob'])
  end

  it 'pulls a kneeling group member only when about to move, never a kneeling passer-by' do
    room.players = [pc('Ann', 'kneeling'), pc('Bob', 'kneeling')]
    room.targets = [OpenStruct.new(type: 'aggressive npc')]
    expect(described_class.to_pull(world, policy)).to be_empty
    expect(described_class.to_pull(world, policy, moving: true).map(&:noun)).to eq(['Bob'])
    expect(described_class.group_member_down?(world)).to be false
    expect(described_class.group_member_down?(world, kneeling: true)).to be true
  end

  it 'sees a stunned group member' do
    expect(described_class.group_member_stunned?(world)).to be false
    room.players = [pc('Ann', 'stunned'), pc('Bob', 'webbed')]
    expect(described_class.group_member_stunned?(world)).to be true
    room.players = [pc('Ann', 'stunned')]
    expect(described_class.group_member_stunned?(world)).to be false
    me[:stunned?] = true
    expect(described_class.group_member_stunned?(world)).to be true
  end
end

RSpec.describe EO::Engine::Actions::Stand do
  let(:me) { OpenStruct.new(dead?: false, muckled?: false, in_rt?: false, in_cast_rt?: false, standing?: false, stance_text: 'offensive') }
  let(:room) { OpenStruct.new(title: '[Kobold Village]') }
  let(:world) { OpenStruct.new(me: me, room: room) }
  let(:stances) { [] }
  let(:sent) { [] }

  def stand(**opts)
    action = described_class.new(world, stance: ->(s) { stances << s; true }, timeout: 0.05, **opts)
    allow(action).to receive(:send_through_ladder) { |cmd| sent << cmd; me[:standing?] = sent.size >= 2; 'You stand back up.' }
    allow(action).to receive(:sleep)
    allow(action).to receive(:stance_at?).and_return(false)
    action
  end

  it "changes nothing when Lich's Stance.at? says we are already in the stand stance" do
    action = stand
    allow(action).to receive(:stance_at?).and_return(true)
    expect(action.call).to be_success
    expect(stances).to eq([])
  end

  it 'sends nothing when someone pulled us up during the roundtime' do
    action = stand
    allow(action).to receive(:settle_rt) { me[:standing?] = true }
    result = action.call
    expect(result).to be_skipped
    expect(result.reason).to eq(:already_standing)
    expect(sent).to eq([])
    expect(stances).to eq([])
  end

  it 'drops to the stand stance, stands, and restores the stance' do
    expect(stand.call).to be_success
    expect(sent).to eq(['stand', 'stand'])
    expect(stances).to eq(['defensive', 'offensive'])
  end

  it 'gives up after the attempts and never stands in the ooze' do
    expect(stand(attempts: 1).call.reason).to eq(:still_down)
    room.title = '[Ooze, Innards]'
    expect(stand.call.reason).to eq(:in_ooze)
  end

  # The loop broke on a failed ladder result and then rewrote it as
  # :still_down, so an interrupt, a death or a resend limit all read as
  # "still down".
  it "keeps the ladder's own failure reason instead of :still_down" do
    action = stand
    allow(action).to receive(:send_and_observe)
      .and_return(EO::Engine::Actions::Result.new(status: :failed, reason: :interrupted))
    result = action.call
    expect(result.status).to eq(:failed)
    expect(result.reason).to eq(:interrupted)
  end
end

RSpec.describe EO::Engine::Behaviors::Survival do
  let(:me) do
    OpenStruct.new(dead?: false, standing?: true, muckled?: false, webbed?: false, sleeping?: false, stunned?: false, in_rt?: false,
                   in_cast_rt?: false, debuffs: []).tap { |m| m.define_singleton_method(:debuff_active?) { |name| m.debuffs.include?(name) } }
  end
  let(:room) { OpenStruct.new(id: 1, title: '[Kobold Village]', players: [], targets: []) }
  let(:world) { OpenStruct.new(me: me, room: room, group_nouns: []) }
  let(:policy) { EO::Engine::Survival::Policy.new(deader: true) }
  let(:survival) { described_class.new(policy: policy) }

  after { EO::Engine::Events.reset! }

  it 'does not want control when all is well' do
    expect(survival.wants_control?(world)).to be false
  end

  it 'reports a death once and fails :dead with on_death :stop' do
    deaths = []
    EO::Engine::Events.on(:died) { |e| deaths << e.data[:on_death] }
    me[:dead?] = true
    expect(survival.wants_control?(world)).to be true
    expect(survival.tick(world).reason).to eq(:dead)
    survival.tick(world)
    expect(deaths).to eq([:stop])
  end

  # The death recovery actions really send while dead: the shared "we
  # died mid-wait" check in Base#call must let them through.
  def scripted(sent)
    ->(action) { allow(action).to receive(:game_send) { |cmd| sent << cmd; 'You have departed.' }; allow(action).to receive(:sleep) }
  end

  it 'departs when asked: DEPART twice and DEPART CONFIRM twice, while dead' do
    policy.on_death = :depart
    me[:dead?] = true
    sent = []
    allow(EO::Engine::Actions::Depart).to(receive(:new).and_wrap_original { |m, *a, **k| m.call(*a, **k).tap(&scripted(sent)) })
    survival.wants_control?(world)
    expect(survival.tick(world).reason).to eq(:departed)
    expect(sent).to eq(%w[depart depart] + ['depart confirm', 'depart confirm'])
  end

  # DEPART gives up the body and the chance of a resurrection, so it is
  # opt-in: depart_switch and dead_man_switch are both false by default and
  # an unconfigured profile only stops. For a player who did opt in, the
  # guard covered the announcement but not the action, so the engine sent
  # DEPART on every tick for as long as it kept ticking.
  it 'departs once, not on every tick while the character stays dead' do
    policy.on_death = :depart
    me[:dead?] = true
    sent = []
    allow(EO::Engine::Actions::Depart).to(receive(:new).and_wrap_original { |m, *a, **k| m.call(*a, **k).tap(&scripted(sent)) })

    10.times do
      survival.wants_control?(world)
      survival.tick(world)
    end

    expect(sent).to eq(%w[depart depart] + ['depart confirm', 'depart confirm'])
  end

  # on_death :depart keeps the engine running after the depart; the flags
  # never reset, so a second death emitted no :died and sent no DEPART.
  it 'announces and departs again after coming back alive and dying again' do
    policy.on_death = :depart
    deaths = []
    EO::Engine::Events.on(:died) { |e| deaths << e.data[:on_death] }
    sent = []
    allow(EO::Engine::Actions::Depart).to(receive(:new).and_wrap_original { |m, *a, **k| m.call(*a, **k).tap(&scripted(sent)) })

    me[:dead?] = true
    survival.wants_control?(world)
    expect(survival.tick(world).reason).to eq(:departed)
    me[:dead?] = false
    expect(survival.wants_control?(world)).to be false
    me[:dead?] = true
    survival.wants_control?(world)
    expect(survival.tick(world).reason).to eq(:departed)

    expect(deaths).to eq(%i[depart depart])
    expect(sent).to eq((%w[depart depart] + ['depart confirm', 'depart confirm']) * 2)
  end

  it 'quits once, the same way' do
    policy.on_death = :quit
    me[:dead?] = true
    sent = []
    allow(EO::Engine::Actions::Command).to(receive(:new).and_wrap_original { |m, *a, **k| m.call(*a, **k).tap(&scripted(sent)) })

    10.times do
      survival.wants_control?(world)
      survival.tick(world)
    end

    expect(sent).to eq(['quit'])
  end

  it 'quits when asked, while dead' do
    policy.on_death = :quit
    me[:dead?] = true
    sent = []
    allow(EO::Engine::Actions::Command).to(receive(:new).and_wrap_original { |m, *a, **k| m.call(*a, **k).tap(&scripted(sent)) })
    survival.wants_control?(world)
    expect(survival.tick(world)).to be_success
    expect(sent).to eq(['quit'])
  end

  it 'refuses to depart while alive, and every other action while dead' do
    depart = EO::Engine::Actions::Depart.new(world)
    expect(depart.call.reason).to eq(:alive)
    me[:dead?] = true
    expect(EO::Engine::Actions::Command.new(world, command: 'stand').call.reason).to eq(:dead)
  end

  it 'holds over a dead player and says so every tick, never as a failure' do
    seen = []
    EO::Engine::Events.on(:deader) { |e| seen << e.data[:players] }
    room.players = [OpenStruct.new(noun: 'Ann', status: 'dead')]
    expect(survival.wants_control?(world)).to be true
    result = survival.tick(world)
    expect(result.reason).to eq(:deader)
    expect(result.failed?).to be false
    survival.tick(world)
    expect(seen).to eq([['Ann'], ['Ann']])
  end

  it 'can begin hunting from a town room containing an unrelated dead player' do
    room.title = '[Town Square]'
    room.players = [OpenStruct.new(noun: 'Ann', status: 'dead')]
    rest = EO::Engine::Behaviors::Rest.new(policy: EO::Engine::Rest::Policy.new)
    rest.start!
    guard = described_class.new(policy: policy, resting: -> { rest.resting? })
    expect(guard.wants_control?(world)).to be false
  end

  it 'still stops for a dead group member during travel when group_deader is enabled' do
    policy.group_deader = true
    room.players = [OpenStruct.new(noun: 'Ann', status: 'dead')]
    world.group_nouns = ['Ann']
    guard = described_class.new(policy: policy, resting: -> { true })
    expect(guard.wants_control?(world)).to be true
    expect(guard.reason).to eq(:deader)
  end

  it 'never pulls a rooted or stunned player, whom the game will not pull up' do
    room.targets = [OpenStruct.new(type: 'aggressive npc')]
    room.players = [['Ann', 'lying down and rooted'], ['Bob', 'stunned prone'], %w[Cal prone]].map { |n, st| OpenStruct.new(noun: n, status: st) }
    expect(EO::Engine::Survival::Predicates.to_pull(world, policy).map(&:noun)).to eq(['Cal'])
  end

  it 'leaves a pull to the fog or drag while a wounded member is got out' do
    out = true
    holding = EO::Engine::Behaviors::Survival.new(policy: policy, getting_out: -> { out })
    room.targets = [OpenStruct.new(type: 'aggressive npc')]
    room.players = [OpenStruct.new(noun: 'Cal', status: 'prone')]
    expect(holding.wants_control?(world)).to be false
    out = false
    expect(holding.wants_control?(world)).to be true
  end

  it 'escapes, stands and pulls through the actions' do
    room.title = '[Temporal Rift]'
    escape = instance_double(EO::Engine::Actions::Escape, call: EO::Engine::Actions::Result.new(status: :success))
    expect(EO::Engine::Actions::Escape).to receive(:new).with(world).and_return(escape)
    survival.wants_control?(world)
    expect(survival.tick(world)).to be_success
    room.title = '[Kobold Village]'
    me[:standing?] = false
    stand = instance_double(EO::Engine::Actions::Stand, call: EO::Engine::Actions::Result.new(status: :success))
    expect(EO::Engine::Actions::Stand).to receive(:new).and_return(stand)
    survival.wants_control?(world)
    survival.tick(world)
    me[:standing?] = true
    room.players = [OpenStruct.new(noun: 'Ann', status: 'sitting')]
    room.targets = [OpenStruct.new(type: 'aggressive npc')]
    pull = instance_double(EO::Engine::Actions::Pull, call: EO::Engine::Actions::Result.new(status: :success))
    expect(EO::Engine::Actions::Pull).to receive(:new).with(world, player: room.players.first).and_return(pull)
    survival.wants_control?(world)
    survival.tick(world)
  end

  describe 'a pull the game refuses' do
    let(:now) { [100.0] }
    let(:asks) { {} }
    let(:survival) { described_class.new(policy: policy, pull_requests: -> { asks }, clock: -> { now.first }) }
    let(:refused) { EO::Engine::Actions::Result.new(status: :success, line: 'You are unable to pull Nisugi to his feet.') }
    let(:pulled) { EO::Engine::Actions::Result.new(status: :success, line: 'You pull Nisugi to his feet.') }

    before do
      world.group_nouns = ['Nisugi']
      room.players = [OpenStruct.new(noun: 'Nisugi', status: 'prone')]
    end

    def pull_with(result)
      action = instance_double(EO::Engine::Actions::Pull, call: result)
      allow(EO::Engine::Actions::Pull).to receive(:new).and_return(action)
      survival.wants_control?(world)
      survival.tick(world)
    end

    it 'stops pulling that player after our own refusal' do
      pull_with(refused)
      expect(survival.wants_control?(world)).to be false
    end

    it 'pulls again once they ask after the refusal' do
      asks['Nisugi'] = 99.0
      pull_with(refused)
      expect(survival.wants_control?(world)).to be false # an ask from before the refusal
      asks['Nisugi'] = 101.0
      expect(survival.wants_control?(world)).to be true
    end

    it 'pulls normally on their next fall once they were up' do
      pull_with(refused)
      room.players = [OpenStruct.new(noun: 'Nisugi', status: '')]
      survival.wants_control?(world)
      room.players = [OpenStruct.new(noun: 'Nisugi', status: 'prone')]
      expect(survival.wants_control?(world)).to be true
    end

    it 'keeps pulling after a pull that worked' do
      pull_with(pulled)
      expect(survival.wants_control?(world)).to be true
    end

    it 'leaves the others on the floor pulled' do
      pull_with(refused)
      room.players << OpenStruct.new(noun: 'Bob', status: 'prone')
      world.group_nouns = %w[Nisugi Bob]
      expect(survival.wants_control?(world)).to be true
      expect(EO::Engine::Survival::Predicates.to_pull(world, policy, refused: ['Nisugi']).map(&:noun)).to eq(['Bob'])
    end
  end

  describe '#pull_wanted' do
    let(:now) { [100.0] }
    let(:survival) { described_class.new(policy: policy, clock: -> { now.first }) }

    before { me[:standing?] = false }

    it 'asks while down and unable to stand, from when it began' do
      me[:muckled?] = true
      survival.wants_control?(world)
      now[0] = 105.0
      survival.wants_control?(world)
      expect(survival.pull_wanted).to eq(100.0)
    end

    it 'does not ask when it can stand on its own' do
      survival.wants_control?(world)
      expect(survival.pull_wanted).to be_nil
    end

    it 'does not ask while rooted, and asks afresh when the root ends' do
      me[:in_rt?] = true
      me.debuffs = ['Rooted']
      survival.wants_control?(world)
      expect(survival.pull_wanted).to be_nil
      now[0] = 110.0
      me.debuffs = []
      survival.wants_control?(world)
      expect(survival.pull_wanted).to eq(110.0)
    end

    it 'takes a refused STAND as rooted before the debuff shows' do
      stand = instance_double(EO::Engine::Actions::Stand,
                              call: EO::Engine::Actions::Result.new(status: :failed, reason: :still_down,
                                                                    line: "You don't seem to be able to move your legs to do that."))
      allow(EO::Engine::Actions::Stand).to receive(:new).and_return(stand)
      survival.wants_control?(world)
      survival.tick(world)
      me[:in_rt?] = true
      survival.wants_control?(world)
      expect(survival.pull_wanted).to be_nil
    end

    it 'stops asking once standing' do
      me[:muckled?] = true
      survival.wants_control?(world)
      me[:standing?] = true
      survival.wants_control?(world)
      expect(survival.pull_wanted).to be_nil
    end
  end

  it 'tracks rooted from the watch and clears it on a new room' do
    survival
    EO::Engine::Events.emit(:rooted)
    expect(survival.rooted?).to be true
    EO::Engine::Events.emit(:entered_room, room: 2)
    expect(survival.rooted?).to be false
  end
end
