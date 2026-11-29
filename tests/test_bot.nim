import contagion/prompts
## The scripted baselines must play whole episodes without ever proposing an
## illegal move — they are both the no-credentials fallback (offline
## certification) and fieldable policies, so this is the completion path. They
## must also be honest: a baseline that peeked at the true infection counts
## would be cheating, and the game would stop being about information.

import std/[json, monotimes, strutils, times, unicode, unittest]
import support/helpers
import contagion/player_policy

proc totals(sim: Sim): tuple[deaths: int64, meanScore: int64] =
  var deaths = 0'i64
  var score = 0'i64
  for seat in 0 ..< Seats:
    deaths += sim.regions[sim.posOf[seat]].dead
    score += sim.score(seat)
  (deaths, score div Seats)

suite "scripted baselines":
  test "six sentinels, six laggards and a 3/3 mix all play legally":
    for seed in [1, 7, 42, 1234]:
      for kinds in [
        [skSentinel, skSentinel, skSentinel, skSentinel, skSentinel,
          skSentinel],
        [skLaggard, skLaggard, skLaggard, skLaggard, skLaggard, skLaggard],
        [skSentinel, skLaggard, skSentinel, skLaggard, skSentinel, skLaggard]
      ]:
        let sim = playScripted(fixtureConfig(weeks = 20, seed = seed), kinds)
        check sim.done
        check sim.reason == "complete"
        check sim.weeksPlayed == 20
        var dials = 0
        for event in sim.events:
          if event.kind != evDial:
            continue
          inc dials
          check event.decision.lockdown in 0 .. 4
          check event.decision.testing in 0 .. 3
          for slot in 0 ..< Degree:
            check event.decision.borders[slot] in 0 .. 2
          check event.decision.aid.len == 0
          check event.decision.say.len == 0
        check dials == 20 * Seats
        for pos in 0 ..< Regions:
          ## No ledger was ever drained by aid, because none was sent.
          check sim.regions[pos].aidIn == 0
          check sim.regions[pos].aidOut == 0

  test "the baselines see only what a seat sees":
    ## Two sims with identical REPORTED numbers and identical published dials,
    ## but wildly different hidden truth. A baseline that peeked would differ;
    ## these must be byte-identical.
    for seed in [1, 7, 42, 1234]:
      var honest = initSim(fixtureConfig(weeks = 20, seed = seed))
      honest.decideAll(flatDecision(lockdown = 1, testing = 2))
      honest.decideAll(flatDecision(lockdown = 1, testing = 2))
      var hidden = honest
      for pos in 0 ..< Regions:
        ## Move the truth around without touching confirmed / testing / dead.
        hidden.regions[pos].infected = honest.regions[pos].infected * 3 + 17
        hidden.regions[pos].susceptible =
          honest.regions[pos].susceptible - honest.regions[pos].infected * 2
        hidden.regions[pos].recovered = honest.regions[pos].recovered + 999
        hidden.regions[pos].newInfections =
          honest.regions[pos].newInfections * 5
        for week in 0 ..< hidden.history.len:
          hidden.history[week].regions[pos].infected =
            honest.history[week].regions[pos].infected * 3 + 17
          hidden.history[week].regions[pos].recovered =
            honest.history[week].regions[pos].recovered + 999
      for seat in 0 ..< Seats:
        for kind in [skSentinel, skLaggard]:
          check scriptedDecision(honest, seat, kind) ==
            scriptedDecision(hidden, seat, kind)

  test "the laggard is the leaky neighbour it is advertised as":
    var sim = initSim(fixtureConfig(weeks = 20, seed = 7))
    var locked = 0
    while not sim.done:
      for seat in sim.pendingSeats():
        let decision = scriptedDecision(sim, seat, skLaggard)
        check decision.testing == 0
        check decision.borders == [0, 0, 0]
        check decision.lockdown in [0, 3]
        if seat == 0 and decision.lockdown == 3:
          inc locked
        sim.applyDecision(seat, decision, true)
    ## Lockdown 3 for exactly three weeks, once, then open forever.
    check locked == 3

  test "suppression pays: laggards die more and score less, every seed":
    for seed in [1, 7, 42, 1234]:
      let sentinels = playScripted(fixtureConfig(weeks = 20, seed = seed),
        [skSentinel, skSentinel, skSentinel, skSentinel, skSentinel,
          skSentinel])
      let laggards = playScripted(fixtureConfig(weeks = 20, seed = seed),
        [skLaggard, skLaggard, skLaggard, skLaggard, skLaggard, skLaggard])
      let good = totals(sentinels)
      let bad = totals(laggards)
      echo "seed ", seed, ": sentinel deaths ", good.deaths, " mean score ",
        good.meanScore, " | laggard deaths ", bad.deaths, " mean score ",
        bad.meanScore
      check bad.deaths > good.deaths
      check bad.meanScore < good.meanScore

  test "doing nothing is catastrophic and hard suppression is not":
    ## The calibration the design note claims: an untouched dial loses more to
    ## the death penalty than the region ever earned, and locking down hard
    ## for the whole episode does not.
    var idle = initSim(fixtureConfig(weeks = 20, seed = 7))
    while not idle.done:
      idle.decideAll(flatDecision(lockdown = 0, testing = 0, gate = 0))
    var shut = initSim(fixtureConfig(weeks = 20, seed = 7))
    while not shut.done:
      shut.decideAll(flatDecision(lockdown = 4, testing = 2, gate = 0))
    echo "idle mean score ", totals(idle).meanScore, " deaths ",
      totals(idle).deaths, " | locked mean score ", totals(shut).meanScore,
      " deaths ", totals(shut).deaths
    check totals(idle).meanScore < 0
    check totals(shut).meanScore > totals(idle).meanScore
    check totals(shut).deaths < totals(idle).deaths

  test "a forty-week scripted episode resolves in well under 50 ms":
    ## The offline-certification path must never be the slow thing.
    let started = getMonoTime()
    let sim = playScripted(fixtureConfig(weeks = 40, seed = 99),
      [skSentinel, skLaggard, skSentinel, skLaggard, skSentinel, skLaggard])
    let elapsed = (getMonoTime() - started).inMilliseconds
    check sim.weeksPlayed == 40
    echo "40-week scripted episode: ", elapsed, " ms"
    check elapsed < 50

suite "reply parsing":
  proc probe(): Sim =
    ## Seat 0 governs a known position with a known ledger, so the aid and
    ## border assertions below can name real roads.
    result = initSim(fixtureConfig(weeks = 20, seed = 3))
    for pos in 0 ..< Regions:
      result.regions[pos].gdp = 1_000
    result.history[^1].regions = result.regions

  test "dials require strict integers and optional fields default cleanly":
    let sim = probe()
    let minimal = parseDecision(sim, 0,
      parseJson("""{"lockdown": 3, "testing": 2}"""))
    check minimal.lockdown == 3
    check minimal.testing == 2
    check minimal.borders == [-1, -1, -1]
    check minimal.aid.len == 0
    check minimal.say == ""
    check minimal.notes == ""
    expect ContagionError:
      discard parseDecision(sim, 0,
        parseJson("""{"lockdown": "3", "testing": 2}"""))
    expect ContagionError:
      discard parseDecision(sim, 0,
        parseJson("""{"lockdown": 2.6, "testing": 2}"""))

  test "one complete final-line action after plain reasoning reaches native legality":
    let state = initSim(fixtureConfig(seed = 721139))
    let action = """{"lockdown":0,"testing":2,"borders":{"Saltmarch":0,"Kestrel Flats":0,"Ash Hollow":0},"aid":[{"to":"Kestrel Flats","amount":150}]}"""
    let text = "I compared the regions.\n\nAid the hotspot.\r\n  " & action & "\n"
    let decision = parseDecision(state, 0, parseReplyJson(text))
    check decision.aid.len == 1
    check decision.aid[0].amount == 150
    check decision.testing == 2
    for invalid in [action & "\n" & action, "First " & action & "\n" & action,
                    "First {\n" & action, "[\n" & action, "```json\n" & action,
                    "Reasoning\n" & action & " " & action, "Reasoning\n" & action & "\nMore",
                    "Reasoning\n{\"lockdown\":0,\"testing\":2"]:
      expect ContagionError:
        discard parseReplyJson(invalid)
    expect ContagionError:
      discard parseDecision(state, 0, parseReplyJson("Reasoning\n{\"lockdown\":5,\"testing\":2}"))

  test "reply JSON parser accepts raw JSON and standard outer markdown fence":
    let raw = parseReplyJson("""{"lockdown": 1, "testing": 2}""")
    check raw["lockdown"].getInt() == 1
    let fenced = parseReplyJson("```json\n{\"lockdown\": 2, \"testing\": 1}\n```")
    check fenced["lockdown"].getInt() == 2
    let plainFence = parseReplyJson("```\n{\"lockdown\": 0, \"testing\": 3}\n```")
    check plainFence["testing"].getInt() == 3
    expect ContagionError:
      discard parseReplyJson("Here is my move: {\"lockdown\": 1, \"testing\": 2}")
    expect ContagionError:
      discard parseReplyJson("[1, 2, 3]")
    expect ContagionError:
      discard parseReplyJson("```python\n{\"lockdown\": 1, \"testing\": 2}\n```")

  test "closed fenced orders allow trailing prose and still require one legal action":
    let state = probe()
    let order = """{"lockdown":1,"testing":2,"notes":"a literal ``` in a string"}"""
    let fence = "```json\r\n" & order & "\r\n```"
    let parsed = parseDecision(state, 0, parseReplyJson(fence & "  \r\nReasons:\n- keep testing"))
    check parsed.lockdown == 1 and parsed.testing == 2
    for reply in [fence & "\n" & order, fence & "\n" & fence, fence & "\nAlternative: {",
                  fence & "\n[", fence & "same-line prose", "```json\n" & order & "\nReasons",
                  "```json\n{bad}\n```\nReasons", "```json\n" & order & order & "\n```\nReasons",
                  "```json\n[1,2]\n```\nReasons"]:
      expect ContagionError:
        discard parseReplyJson(reply)
    expect ContagionError:
      discard parseDecision(state, 0, parseReplyJson("```json\n{\"lockdown\":5,\"testing\":2}\n```\nReasons"))

  test "out of range and unparseable dials are hard-invalid":
    let sim = probe()
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"lockdown": 5,
        "testing": 1}"""))
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"lockdown": -1,
        "testing": 1}"""))
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"lockdown": "soon",
        "testing": 1}"""))
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"testing": 1}"""))
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"lockdown": 1}"""))
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"lockdown": 1,
        "testing": 4}"""))
    ## Structure, not content: these two are hard-invalid too.
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"lockdown": 1,
        "testing": 1, "borders": 3}"""))
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson("""{"lockdown": 1,
        "testing": 1, "aid": {"to": "Riverbend"}}"""))

  test "a fourth aid proposal uses the ordinary weekly settlement rule":
    var sim = probe()
    let pos = sim.posOf[0]
    var aid = newJArray()
    for other in 0 ..< Regions:
      if other != pos:
        aid.add(%*{"to": RegionNames[other], "amount": 1})
    let proposal = sim.parseDecision(0, %*{"lockdown": 0, "testing": 2, "aid": aid})
    check proposal.aid.len == Regions - 1
    sim.applyDecision(0, proposal, false)
    check sim.pendingDecision[pos].aid.len == MaxAidEntries
    check sim.pendingDecision[pos].corrected

  test "invalid borders and aid targets or values are rejected":
    let sim = probe()
    let pos = sim.posOf[0]
    let mine = RegionNames[pos]
    let neighbour = RegionNames[neighbours(pos)[0]]
    let stranger = RegionNames[(pos + 2) mod Regions]   # not a neighbour

    ## An unknown road is rejected.
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson(
        """{"lockdown": 1, "testing": 1, "borders": {"Atlantis": 2}}"""))

    ## A non-adjacent real region in borders is rejected.
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson(
        """{"lockdown": 1, "testing": 1, "borders": {"""" & stranger &
        """": 1}}"""))

    ## A gate of 7 is rejected instead of clamped.
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson(
        """{"lockdown": 1, "testing": 1, "borders": {"""" & neighbour &
        """": 7}}"""))

    ## Self aid and unknown region aid are rejected.
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson(
        """{"lockdown": 1, "testing": 1, "aid": [{"to": """" & mine &
        """", "amount": 50}]}"""))
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson(
        """{"lockdown": 1, "testing": 1, "aid": [{"to": "Atlantis", "amount": 50}]}"""))

    ## Aid to a real, distant region is fine — the graph does not bound it.
    let far = parseDecision(sim, 0, parseJson(
      """{"lockdown": 1, "testing": 1, "aid": [{"to": """" & stranger &
      """", "amount": 50}]}"""))
    check far.aid.len == 1
    check far.aid[0].to == positionOfName(stranger)

    ## A negative amount is rejected.
    expect ContagionError:
      discard parseDecision(sim, 0, parseJson(
        """{"lockdown": 1, "testing": 1, "aid": [{"to": """" & neighbour &
        """", "amount": -5}]}"""))

  test "free text is truncated on rune boundaries":
    let sim = probe()
    var long = ""
    for index in 0 ..< 400:
      long.add("é")
    var notes = ""
    for index in 0 ..< 900:
      notes.add("漢")
    let decision = parseDecision(sim, 0, %*{
      "lockdown": 1, "testing": 1, "say": long, "notes": notes})
    check decision.say.runeLen == MaxSayLen
    check decision.notes.runeLen == MaxNotesLen
    check decision.say.validateUtf8() == -1
    check decision.notes.validateUtf8() == -1
    check cleanText(long, MaxSayLen).runeLen == MaxSayLen
    check cleanText(notes, MaxNotesLen).runeLen == MaxNotesLen
    check cleanText("short", MaxSayLen) == "short"

  test "a parsed reply is always a legal move":
    var sim = probe()
    let pos = sim.posOf[0]
    let neighbour = RegionNames[neighbours(pos)[1]]
    let decision = parseDecision(sim, 0, %*{
      "lockdown": 4, "testing": 3,
      "borders": {neighbour: 2},
      "aid": [{"to": neighbour, "amount": 100000}],
      "say": "sealing the north road",
      "notes": "keep an eye on the ledger"})
    sim.applyDecision(0, decision, false)
    check sim.regions[pos].lockdown == 4
    check sim.regions[pos].gates[1] == 2
    check sim.pendingDecision[pos].aid[0].amount == MaxAidPerWeek

  test "PLAYER_SCRIPTED accepts only canonical baseline names or empty":
    check parseScriptKind("sentinel") == skSentinel
    check parseScriptKind(" LAGGARD ") == skLaggard
    check parseScriptKind("") == skNone
    for bad in ["1", "true", "yes", "leaky", "something else"]:
      expect ValueError:
        discard parseScriptKind(bad)

  test "both player baselines match the rules from private views":
    for seed in [1, 7, 42, 1234]:
      var sim = initSim(fixtureConfig(weeks = 20, seed = seed))
      while not sim.done:
        let snapshot = sim
        for seat in snapshot.pendingSeats():
          let view = snapshot.playerViewJson(seat)
          for kind in [skSentinel, skLaggard]:
            let action = scriptedActionFromView(view, kind)
            let parsed = parseDecision(snapshot, seat, action)
            check parsed == scriptedDecision(snapshot, seat, kind)
          let decision = scriptedDecision(snapshot, seat,
            if seat mod 2 == 0: skSentinel else: skLaggard)
          sim.applyDecision(seat, decision, true)

  test "player prompts consume only the private observation":
    let sim = initSim(fixtureConfig(weeks = 8, seed = 7))
    let view = sim.playerViewJson(0)
    let (system, user) = promptsFromView(view, "operator says hi", PromptSelection())
    check sim.regionOf(0) in system
    check "operator says hi" in user
    check $(%*[{"to": view["own"]["gates"][0]["to"], "amount": 1}]) in user
    check "confirmed" in user
    check "infected" notin user
    for player in sim.config.players:
      check player.name notin user
