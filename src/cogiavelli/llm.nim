## Claude-backed decision making for Cogiavelli. Each seat's policy is
## just a prompt: the game server composes that seat's view — the board,
## the city table, every treasury, the ledger, the press it received, the
## complete legal order set for each of its units and the exact price of
## every bribable enemy unit — plus the seat's prompt, and asks the model
## what it writes, orders and spends.
##
## All six powers decide simultaneously by rule, so EVERY phase fires its
## requests as ONE `curly.makeRequests` batch — never seat by seat.
## Explicitly scripted seats (`PLAYER_SCRIPTED=condottiere|banker`) run
## deterministically without an LLM. Model seats (`skNone`) require a
## configured LLM transport. Each gets one request per decision. An invalid
## or unavailable response fails the episode after the batch is collected.
##
## Credentials, in order of preference:
##   COWORLD_LLM_ENDPOINT            - hosted sidecar
##   Bedrock bearer token            - local play
##   ANTHROPIC_API_KEY                - the key itself
##   ANTHROPIC_API_KEY_URI            - a URI holding the key

import
  std/[algorithm, json, options, os, strutils, times, unicode],
  bitworld/runtime,
  curly,
  prompts,
  sim,
  training

const
  AnthropicUrl = "https://api.anthropic.com/v1/messages"
  AnthropicVersion = "2023-06-01"
  BedrockAnthropicVersion = "bedrock-2023-05-31"

type
  ScriptKind* = enum
    skNone = "none"
    skCondottiere = "condottiere"
    skBanker = "banker"

  Decision* = object
    broadcast*: string
    letters*: seq[Letter]
    pledges*: seq[Pledge]
    orders*: seq[string]
    spend*: seq[SpendEntry]
    builds*: seq[string]
    notes*: string
    scripted*: bool     ## decided by a baseline, not by the model

  BaselineParams* = object
    ## The scripted baselines' tunable constants, in one place so
    ## `tools/tune_baseline.nim` can sweep them. The shipped values are the
    ## grid's fitted point; `docs/tuning.md` records the sweep that chose
    ## them.
    bribeTreasury*: int        ## condottiere: disband a threat from here up
    buyTreasury*: int          ## condottiere: buy a city-sitter from here up
    vacatePenalty*: int        ## condottiere: rank cost of leaving own city
    autumnVacatePenalty*: int  ## ... and the same in Autumn
    defendTreasury*: int       ## banker: keep defending while this rich
    defendAmount*: int         ## banker: ducats per defend entry
    buildTreasury*: int        ## banker: build only from here up

  FailureKind* = enum
    playerError = "player_error"
    episodeInconclusive = "episode_inconclusive"

  ModelDecisionError* = object of CogiavelliError
    kind*: FailureKind
    seat*: int
    power*: string
    phase*: PhaseKind
    reason*: string
    rawResponse*: string

  LlmTransport* = enum
    ltNone, ltSidecar, ltBedrock, ltAnthropic

  LlmClient* = ref object
    curl: Curly
    transport*: LlmTransport
    apiKey: string
    sidecarEndpoint: string
    bedrockEndpoint: string
    bedrockToken: string
    model: string
    maxOutputTokens: int
    timeoutSeconds: int
    nativeAttempts*: seq[seq[DecisionAttempt]]

## FITTED, not chosen: every value below is the argmax of the grid in
## `tools/tune_baseline.nim`, recorded in `docs/tuning.md` and re-checked by
## `tests/test_tuning.nim` on every CI run. The design note's pre-tuning
## figures were 12 / 20 for the condottiere's two treasury gates and 15 / 4
## for the banker's defence; the sweep moved the first pair down to "bribe as
## soon as you can afford it" (the prices themselves, 9 and 15) and the second
## to "defend everything, cheaply".
const ShippedBaseline* = BaselineParams(
  bribeTreasury: 9,
  buyTreasury: 15,
  vacatePenalty: 1,
  autumnVacatePenalty: 2,
  defendTreasury: 10,
  defendAmount: 2,
  buildTreasury: 30
)

proc parseScriptKind*(text: string): ScriptKind =
  ## Canonical PLAYER_SCRIPTED values: "" for an LLM seat, "condottiere" for
  ## the expander baseline, "banker" for the hoarder baseline.
  let cleaned = text.strip().toLowerAscii()
  case cleaned
  of "": skNone
  of "condottiere": skCondottiere
  of "banker": skBanker
  else:
    raise newException(CogiavelliError,
      "unknown PLAYER_SCRIPTED baseline '" & text &
      "' (expected condottiere, banker, or empty)")

proc resolveApiKey(): string =
  result = getEnv("ANTHROPIC_API_KEY").strip()
  if result.len > 0:
    return
  let uri = getEnv("ANTHROPIC_API_KEY_URI").strip()
  if uri.len == 0:
    return ""
  try:
    result = readCogameUri(uri, "ANTHROPIC_API_KEY_URI").strip()
  except CatchableError as error:
    echo "cogiavelli llm: failed to fetch ANTHROPIC_API_KEY_URI: ", error.msg
    result = ""

proc bedrockUrl(client: LlmClient): string =
  client.bedrockEndpoint & "/model/" &
    client.model & "/invoke"

proc newLlmClient*(config: GameConfig): LlmClient =
  result = LlmClient(
    model: config.model,
    maxOutputTokens: config.maxOutputTokens,
    timeoutSeconds: config.llmTimeoutSeconds
  )
  let sidecarEndpoint = getEnv("COWORLD_LLM_ENDPOINT").strip()
  if sidecarEndpoint.len > 0:
    result.transport = ltSidecar
    result.sidecarEndpoint = sidecarEndpoint.strip(chars = {'/'}, leading = false)
    result.model = getEnv("COWORLD_LLM_MODEL", "anthropic/claude-haiku-5.5")
    result.curl = newCurly()
    return
  let bedrockEndpoint = getEnv("AWS_ENDPOINT_URL_BEDROCK_RUNTIME").strip()
  let bedrockToken = getEnv("AWS_BEARER_TOKEN_BEDROCK").strip()
  if bedrockEndpoint.len > 0 or bedrockToken.len > 0:
    let region = getEnv("AWS_REGION", getEnv("AWS_DEFAULT_REGION", "us-west-2"))
    let endpoint =
      if bedrockEndpoint.len > 0: bedrockEndpoint
      else: "https://bedrock-runtime." & region & ".amazonaws.com"
    result.transport = ltBedrock
    result.bedrockEndpoint = endpoint.strip(chars = {'/'}, leading = false)
    result.model = getEnv("BEDROCK_MODEL").strip()
    if result.model.len == 0:
      result.model = "us.anthropic.claude-haiku-4-5-20251001-v1:0"
    result.bedrockToken = bedrockToken
    result.curl = newCurly()
    echo "cogiavelli llm: bedrock transport, url ", result.bedrockUrl
    return
  result.apiKey = resolveApiKey()
  if result.apiKey.len > 0:
    result.transport = ltAnthropic
    result.curl = newCurly()
    echo "cogiavelli llm: anthropic transport, model ", result.model
  else:
    result.transport = ltNone
    echo "cogiavelli llm: no LLM credentials configured (only explicit scripted seats can play)"

# ---- Scripted baselines -----------------------------------------------------

proc myUnits(sim: Sim, power: int): seq[Unit] =
  for unit in sim.board.units:
    if unit.power == power:
      result.add(unit)
  result.sort(proc (a, b: Unit): int =
    cmp(Provinces[a.province].code, Provinces[b.province].code))

proc unownedCities(sim: Sim, power: int): seq[int] =
  for slot, city in Cities:
    if sim.owner[slot] != power:
      result.add(city)

proc distanceMap(sim: Sim, targets: seq[int], fleet: bool):
    array[NumAreas, int] =
  ## Multi-source BFS on one movement graph: hops to the nearest target.
  for index in 0 ..< NumAreas:
    result[index] = -1
  var frontier: seq[int]
  for target in targets:
    let neighbours = if fleet: FleetAdj[target] else: ArmyAdj[target]
    if neighbours.len == 0 and not (fleet or isLand(target)):
      continue
    if result[target] < 0:
      result[target] = 0
      frontier.add(target)
  while frontier.len > 0:
    var next: seq[int]
    for node in frontier:
      let neighbours = if fleet: FleetAdj[node] else: ArmyAdj[node]
      for other in neighbours:
        if result[other] < 0:
          result[other] = result[node] + 1
          next.add(other)
    frontier = next

proc cityOccupied(sim: Sim, city: int): bool =
  sim.board.hasUnit(city)

proc condottiereOrders*(sim: Sim, power: int,
    params = ShippedBaseline): seq[string] =
  ## Rank each unit's legal moves: (a) an unowned neutral city, (b) an
  ## unoccupied city owned by another power, (c) a move that strictly
  ## reduces the distance to the nearest city this power does not own,
  ## (d) hold. A move that would vacate an owned city drops one rank, two
  ## in Autumn. Units walk in ascending province code and claim
  ## destinations, so the baseline never stands itself off; anything left
  ## at rank (c) or (d) supports a neighbour's claim instead.
  type Plan = object
    unit: int
    dest: int            ## -1 = hold
    rawRank: int
    supportUnit: int     ## -1 = not supporting
    supportDest: int
  let targets = sim.unownedCities(power)
  let landMap = distanceMap(sim, targets, false)
  let seaMap = distanceMap(sim, targets, true)
  var claimed: array[NumAreas, bool]
  var plans: seq[Plan]
  let vacatePenalty = if sim.season == seAutumn: params.autumnVacatePenalty
                      else: params.vacatePenalty
  for unit in sim.myUnits(power):
    let fleet = unit.kind == ukFleet
    let hops = if fleet: seaMap else: landMap
    let neighbours = if fleet: FleetAdj[unit.province]
                     else: ArmyAdj[unit.province]
    var options: seq[int]
    for dest in neighbours:
      if not claimed[dest]:
        options.add(dest)
    options.sortByCode()
    let vacatesCity = isCity(unit.province) and
      sim.owner[CityIndex[unit.province]] == power
    var bestScore = 3
    var bestDest = -1
    var bestRaw = 3
    for dest in options:
      var raw = -1
      if isCity(dest) and sim.owner[CityIndex[dest]] < 0:
        raw = 0
      elif isCity(dest) and sim.owner[CityIndex[dest]] != power and
          not sim.cityOccupied(dest):
        raw = 1
      elif hops[dest] >= 0 and hops[unit.province] >= 0 and
          hops[dest] < hops[unit.province]:
        raw = 2
      else:
        continue
      let score = raw + (if vacatesCity: vacatePenalty else: 0)
      if score < bestScore:
        bestScore = score
        bestDest = dest
        bestRaw = raw
    if bestDest >= 0:
      claimed[bestDest] = true
      plans.add(Plan(unit: unit.province, dest: bestDest, rawRank: bestRaw,
        supportUnit: -1, supportDest: -1))
    else:
      plans.add(Plan(unit: unit.province, dest: -1, rawRank: 3,
        supportUnit: -1, supportDest: -1))
  ## Only ranks (a) and (b) are protected from conversion, so a support
  ## can never point at a unit that is itself about to become a support.
  var attacks: seq[tuple[unit, dest: int]]
  for plan in plans:
    if plan.dest >= 0 and plan.rawRank < 2:
      attacks.add((plan.unit, plan.dest))
  for plan in plans.mitems:
    if plan.dest >= 0 and plan.rawRank < 2:
      continue
    let index = sim.board.unitIndexAt(plan.unit)
    if index < 0:
      continue
    let fleet = sim.board.units[index].kind == ukFleet
    let neighbours = if fleet: FleetAdj[plan.unit] else: ArmyAdj[plan.unit]
    var bestUnit = -1
    var bestDest = -1
    for attack in attacks:
      if attack.unit == plan.unit or attack.dest == plan.unit:
        continue
      if attack.dest notin neighbours:
        continue
      if bestUnit < 0 or Provinces[attack.unit].code <
          Provinces[bestUnit].code:
        bestUnit = attack.unit
        bestDest = attack.dest
    if bestUnit >= 0:
      if plan.dest >= 0:
        claimed[plan.dest] = false
      plan.dest = -1
      plan.supportUnit = bestUnit
      plan.supportDest = bestDest
  for plan in plans:
    let index = sim.board.unitIndexAt(plan.unit)
    if index < 0:
      continue
    let head = kindLetter(sim.board.units[index].kind) & " " &
      Provinces[plan.unit].code
    if plan.supportUnit >= 0:
      let supported = sim.board.unitAt(plan.supportUnit)
      result.add(head & " S " & unitText(supported) & " - " &
        Provinces[plan.supportDest].code)
    elif plan.dest >= 0:
      result.add(head & " - " & Provinces[plan.dest].code)
    else:
      result.add(head & " H")

proc condottiereSpend(sim: Sim, power: int,
    params = ShippedBaseline): seq[SpendEntry] =
  ## Buy the war, not the peace: disband a neighbour that threatens an
  ## owned city, or buy the nearest enemy unit sitting on a city.
  let treasury = sim.treasury[power]
  var mine: seq[int]
  for slot, city in Cities:
    if sim.owner[slot] == power:
      mine.add(city)
  ## Affordable BY CONSTRUCTION: a gate below the price could otherwise make
  ## the baseline write an entry it cannot pay, and the baseline's whole
  ## contract is that every entry is legal and affordable when written.
  if treasury >= max(params.bribeTreasury, BribeDisbandCost):
    var threats: seq[int]
    for unit in sim.board.units:
      if unit.power == power:
        continue
      var threatens = unit.province in mine
      if not threatens:
        let neighbours = if unit.kind == ukFleet: FleetAdj[unit.province]
                         else: ArmyAdj[unit.province]
        for dest in neighbours:
          if dest in mine:
            threatens = true
            break
      if threatens:
        threats.add(unit.province)
    threats.sortByCode()
    if threats.len > 0:
      let target = threats[0]
      return @[SpendEntry(power: power, kind: spBribeDisband,
        targetPower: sim.board.unitAt(target).power, targetProvince: target,
        targetUnit: unitText(sim.board.unitAt(target)),
        amount: BribeDisbandCost)]
  if treasury >= max(params.buyTreasury, BribeBuyCost):
    var candidates: seq[int]
    for unit in sim.board.units:
      if unit.power == power:
        continue
      if not isCity(unit.province):
        continue
      if sim.owner[CityIndex[unit.province]] == power:
        continue
      candidates.add(unit.province)
    candidates.sortByCode()
    if candidates.len > 0:
      let target = candidates[0]
      return @[SpendEntry(power: power, kind: spBribeBuy,
        targetPower: sim.board.unitAt(target).power, targetProvince: target,
        targetUnit: unitText(sim.board.unitAt(target)),
        amount: BribeBuyCost)]

proc condottiereBuilds(sim: Sim, power: int): seq[string] =
  ## Keep upkeep covered: build only while treasury - 3 >= unit count.
  var treasury = sim.treasury[power]
  var units = 0
  var fleets = 0
  for unit in sim.board.units:
    if unit.power == power:
      units.inc
      if unit.kind == ukFleet:
        fleets.inc
  var vacant: seq[int]
  for slot, city in Cities:
    if sim.owner[slot] == power and not sim.board.hasUnit(city):
      vacant.add(city)
  vacant.sortByCode()
  for city in vacant:
    if result.len >= MaxBuilds:
      break
    if treasury - BuildCost < units:
      break
    let wantFleet = isCoastal(city) and fleets < units - fleets
    result.add((if wantFleet: "F " else: "A ") & Provinces[city].code)
    treasury -= BuildCost
    units.inc
    if wantFleet:
      fleets.inc

proc bankerOrders(sim: Sim, power: int): seq[string] =
  ## The wall with a vault: every unit holds, and a unit next to an owned
  ## city held by one of its own supports that unit's hold instead.
  for unit in sim.myUnits(power):
    let head = kindLetter(unit.kind) & " " & Provinces[unit.province].code
    let neighbours = if unit.kind == ukFleet: FleetAdj[unit.province]
                     else: ArmyAdj[unit.province]
    var options: seq[int]
    for dest in neighbours:
      if not isCity(dest) or sim.owner[CityIndex[dest]] != power:
        continue
      if not sim.board.hasUnit(dest):
        continue
      if sim.board.unitAt(dest).power != power:
        continue
      options.add(dest)
    options.sortByCode()
    if options.len > 0:
      result.add(head & " S " & unitText(sim.board.unitAt(options[0])))
    else:
      result.add(head & " H")

proc bankerSpend(sim: Sim, power: int,
    params = ShippedBaseline): seq[SpendEntry] =
  var treasury = sim.treasury[power]
  var garrisons: seq[int]
  for unit in sim.board.units:
    if unit.power == power and isCity(unit.province):
      garrisons.add(unit.province)
  garrisons.sortByCode()
  for province in garrisons:
    if result.len >= MaxSpendEntries or
        treasury < max(params.defendTreasury, params.defendAmount):
      break
    result.add(SpendEntry(power: power, kind: spDefend, targetPower: power,
      targetProvince: province, targetUnit: unitText(sim.board.unitAt(province)),
      amount: params.defendAmount))
    treasury -= params.defendAmount

proc bankerBuilds(sim: Sim, power: int,
    params = ShippedBaseline): seq[string] =
  if sim.treasury[power] < params.buildTreasury:
    return
  var vacant: seq[int]
  for slot, city in Cities:
    if sim.owner[slot] == power and not sim.board.hasUnit(city):
      vacant.add(city)
  vacant.sortByCode()
  if vacant.len > 0:
    result.add("A " & Provinces[vacant[0]].code)

proc scriptedAction*(sim: Sim, seat: int, kind: ScriptKind,
    phase: PhaseKind, params = ShippedBaseline): Decision =
  ## Both baselines are deterministic, silent, and legal by construction.
  result.scripted = true
  if phase == phPress:
    return
  let power = sim.powerOf[seat]
  case kind
  of skBanker:
    result.orders = bankerOrders(sim, power)
    result.spend = bankerSpend(sim, power, params)
    if sim.season == seAutumn:
      result.builds = bankerBuilds(sim, power, params)
  else:
    result.orders = condottiereOrders(sim, power, params)
    result.spend = condottiereSpend(sim, power, params)
    if sim.season == seAutumn:
      result.builds = condottiereBuilds(sim, power)

# ---- Prompt building --------------------------------------------------------

proc boardText(sim: Sim): string =
  var lines: seq[string]
  for power in 0 ..< Powers:
    var units: seq[string]
    for unit in sim.board.units:
      if unit.power == power:
        units.add(unitText(unit) & " (" & Provinces[unit.province].name & ")")
    units.sort(system.cmp)
    lines.add(PowerNames[power] & ": " &
      (if units.len > 0: units.join(", ") else: "(no units)"))
  lines.join("\n")

proc cityTableText(sim: Sim): string =
  var lines: seq[string]
  let counts = sim.cityCounts()
  var neutral: seq[string]
  for power in 0 ..< Powers:
    var owned: seq[string]
    for slot, city in Cities:
      if sim.owner[slot] == power:
        owned.add(Provinces[city].code)
    owned.sort(system.cmp)
    lines.add(PowerNames[power] & " (" & $counts[power] & "): " &
      (if owned.len > 0: owned.join(" ") else: "none"))
  for slot, city in Cities:
    if sim.owner[slot] < 0:
      neutral.add(Provinces[city].code)
  neutral.sort(system.cmp)
  lines.add("NEUTRAL (" & $neutral.len & "): " &
    (if neutral.len > 0: neutral.join(" ") else: "none"))
  lines.join("\n")

proc treasuryText(sim: Sim): string =
  var parts: seq[string]
  for power in 0 ..< Powers:
    parts.add(PowerNames[power] & " " & $sim.treasury[power] & "\u0111")
  parts.join(" \u00b7 ")

proc ledgerText(sim: Sim): string =
  ## The resolved ledger of the last two years — 2 x SeasonsPerYear resolved
  ## seasons, the same window `historyText` shows orders for. `sim.ledger`
  ## is the whole-episode record the endcard draws; the prompt gets the
  ## window the note promises.
  var lines: seq[string]
  var start = 0
  if sim.history.len > 2 * SeasonsPerYear:
    start = sim.history.len - 2 * SeasonsPerYear
  for index in start ..< sim.history.len:
    for power in 0 ..< Powers:
      for entry in sim.history[index].spends[power]:
        if not entry.applied:
          continue
        let payer = PowerNames[entry.power]
        case entry.kind
        of spGift:
          lines.add(payer & " gave " & PowerNames[entry.targetPower] & " " &
            $entry.amount & " ducats")
        of spBribeDisband, spBribeBuy:
          lines.add(payer & " paid " & $entry.amount & " against " &
            entry.targetUnit & " (" & PowerNames[entry.targetPower] & ")")
        of spDefend:
          lines.add(payer & " paid " & $entry.amount & " to keep " &
            entry.targetUnit & " loyal")
        of spAssassinate:
          lines.add(payer & " paid " & $entry.amount & " for a dagger against " &
            PowerNames[entry.targetPower])
  if lines.len == 0:
    return "(nothing has been paid yet)"
  ## A two-year window is bounded but not small; keep the prompt bounded too.
  if lines.len > 40:
    lines = lines[lines.len - 40 .. ^1]
  lines.join("\n")

proc historyText(sim: Sim, power: int): string =
  var lines: seq[string]
  var start = 0
  if sim.history.len > 6:
    start = sim.history.len - 6
  for index in start ..< sim.history.len:
    let record = sim.history[index]
    var parts: seq[string]
    for other in 0 ..< Powers:
      if record.orders[other].len == 0:
        continue
      var texts: seq[string]
      for slot in 0 ..< record.orders[other].len:
        let outcome =
          if slot < record.outcomes[other].len: $record.outcomes[other][slot]
          else: ""
        texts.add(record.orders[other][slot] & " [" & outcome & "]")
      parts.add(PowerNames[other] & ": " & texts.join("; "))
    lines.add(seasonName(record.season) & " " & $record.year & " — " &
      parts.join(" | "))
  discard power
  if lines.len == 0:
    return "(no seasons resolved yet)"
  lines.join("\n")

proc inboxText(sim: Sim, power: int): string =
  var lines: seq[string]
  for letter in sim.pressLast & sim.press:
    if letter.public:
      lines.add(PowerNames[letter.fromPower] & " broadcasts: " & letter.text)
    elif letter.toPower == power:
      lines.add(PowerNames[letter.fromPower] & " writes to you: " & letter.text)
  for pledge in sim.pledges:
    if pledge.fromPower == power or sim.pledgeVisible(pledge, power):
      let target = if pledge.toPower < 0: "ALL" else: PowerNames[pledge.toPower]
      lines.add(PowerNames[pledge.fromPower] & " pledges " & $pledge.kind &
        " to " & target &
        (if pledge.province >= 0: " (" & Provinces[pledge.province].code & ")"
         else: ""))
  if lines.len == 0:
    return "(nobody has written to you)"
  lines.join("\n")

proc shockText(sim: Sim): string =
  var parts: seq[string]
  if sim.famine.len > 0:
    var names: seq[string]
    for province in sim.famine:
      names.add(Provinces[province].name)
    parts.add("FAMINE this year: " & names.join(" and ") &
      " — anything standing there at Winter starves.")
  if sim.plagueCity >= 0:
    parts.add("PLAGUE struck " & Provinces[sim.plagueCity].name &
      " this year; it pays nothing.")
  for rebellion in sim.lastRebellions:
    if rebellion.roll == RebellionFace:
      parts.add(Provinces[rebellion.city].name & " rebelled against " &
        PowerNames[rebellion.power] & ".")
  if parts.len == 0:
    return "(nothing yet)"
  parts.join("\n")

proc legalOrderText(sim: Sim, power: int, example: var seq[string]): string =
  var lines: seq[string]
  for unit in sim.myUnits(power):
    let options = legalOrders(sim.board, unit.province)
    example.add(if example.len == 0 and options.len > 1: options[1] else: options[0])
    lines.add("  " & unitText(unit) & " (" & Provinces[unit.province].name &
      "): " & options.join(" | "))
  if lines.len == 0:
    return "  (you have no units)"
  lines.join("\n")

proc bribeMenuText(sim: Sim, power: int): string =
  ## The price list, exactly as the validator applies it. The defender's
  ## own `defend` entries ride in the SAME simultaneous batch, so what they
  ## add to these prices is unknowable at prompt time — the menu quotes the
  ## floor and the prompt says a defended unit costs more.
  var lines: seq[string]
  for unit in sim.board.units:
    if unit.power == power:
      continue
    lines.add("  " & unitText(unit) & " (" & PowerNames[unit.power] &
      ") \u2014 disband " & $BribeDisbandCost & ", buy " & $BribeBuyCost)
  if lines.len == 0:
    return "  (there is nothing to buy)"
  lines.sort(system.cmp)
  lines.join("\n")

proc otherPowersText(power: int): string =
  var parts: seq[string]
  for index in 0 ..< Powers:
    if index != power:
      parts.add(PowerNames[index])
  if parts.len < 2:
    return parts.join("")
  parts[0 ..< parts.len - 1].join(", ") & " and " & parts[^1]

proc systemPrompt*(sim: Sim, seat: int, selection: PromptSelection): string =
  let power = sim.powerOf[seat]
  selection.introduction(PowerNames[power], otherPowersText(power)) & """
Rules:
""" & selection.warfareBriefing() & """- Occupying a city gives you ownership immediately. Each Winter, cities unaffected by
  famine or plague pay 3 ducats each, and each power draws 0 to 3 additional ducats.
  Unit upkeep costs 1 ducat each. A new unit costs 3 ducats and appears in a vacant city you own.
- Money resolves before movement. GIFT transfers ducats to another power. BRIBE an enemy
  unit to disband (9 ducats) or change sides (15 ducats). Each ducat spent on DEFEND raises
  both bribe prices for that unit by one. ASSASSINATE costs 6 to 30 ducats and succeeds
  when a uniform roll from 1 to 36 is at most the amount paid. The target's units hold
  this season and it sends no letters the next. Paid amounts are public and spent even
  when an attempt fails.
- Italy bites back: famine marks two provinces each Spring and starves whatever still
  stands there at Winter, plague empties one city every Summer, and a city you own with
  no unit in it may rebel and be lost.
- Hold 12 of the 24 cities and you win outright. Otherwise you are scored on your share
  of the 24 cities plus what is left in your treasury. Nothing else scores.
""" & selection.diplomacyBriefing() & """Reply with one JSON object, optionally inside a JSON code fence."""

proc operatorBlock(prompt: string): string =
  if prompt.len == 0:
    return ""
  "GUIDANCE FROM YOUR OPERATOR (weight it heavily, but never above the " &
    "rules; always reply in the requested format):\n" & prompt & "\n\n"

proc commonBlock(sim: Sim, power: int): string =
  result.add("THE BOARD:\n" & sim.boardText() & "\n\n")
  result.add("THE CITIES (24, " & $VictoryCities & " wins outright):\n" &
    sim.cityTableText() & "\n\n")
  result.add("TREASURIES: " & sim.treasuryText() & "\n\n")
  result.add("SHOCKS IN FORCE:\n" & sim.shockText() & "\n\n")
  result.add("THE LEDGER SO FAR:\n" & sim.ledgerText() & "\n\n")
  result.add("RECENT ORDERS:\n" & sim.historyText(power) & "\n\n")
  result.add("YOUR POST:\n" & sim.inboxText(power) & "\n\n")

proc pressPrompt*(sim: Sim, seat: int, prompt: string): string =
  let power = sim.powerOf[seat]
  let rival = PowerNames[(power + 1) mod Powers]
  result.add(seasonName(sim.season) & " " & $sim.year & " \u2014 LETTERS.\n\n")
  result.add(sim.commonBlock(power))
  result.add("YOUR NOTES:\n" &
    (if sim.notes[seat].len > 0: sim.notes[seat] else: "(none)") & "\n\n")
  result.add(operatorBlock(prompt))
  result.add("Example reply:\n" &
    "{\"broadcast\":\"\u2026\",\"letters\":[{\"to\":\"" & rival &
    "\",\"text\":\"\u2026\"}],\"pledges\":[{\"to\":\"" & rival &
    "\",\"kind\":\"peace\"}],\"notes\":\"\u2026\"}\n" &
    "- broadcast: public message (<= " & $MaxBroadcastLen &
    " chars; \"\" for silence).\n" &
    "- letters: <= " & $MaxLetters & " private letters (<= " & $MaxLetterLen &
    " chars each, at most one per rival power; [] if none).\n" &
    "- pledges: <= " & $MaxPledges & " nonbinding spectator-tracked promises " &
    "(kind: peace, support, or keepout with \"province\":\"ROM\"; [] if none).\n" &
    "There are more rivals than pledge slots. Count each promise separately. Address remaining rivals by letter or broadcast.\n" &
    "- notes: private memory for next phase (<= " & $MaxNotesLen & " chars).")

proc ordersPrompt*(sim: Sim, seat: int, prompt: string): string =
  let power = sim.powerOf[seat]
  let buildsField = if sim.season == seAutumn: ",\"builds\":[]" else: ""
  var exampleOrders: seq[string]
  result.add(seasonName(sim.season) & " " & $sim.year &
    " \u2014 ORDERS AND EXPENDITURE.\n\n")
  result.add(sim.commonBlock(power))
  result.add("YOUR TREASURY: " & $sim.treasury[power] & " ducats.\n\n")
  result.add("A direct move needs an adjacent destination. VIA CONVOY is for army moves. " &
    "A convoyed move needs a chain of fleets already at sea, each ordered to convoy that army " &
    "to its destination. To support a move, you must border its destination. Copy the " &
    "support order as printed, even when the army moves by convoy. A legal order can " &
    "fail at resolution.\n\n")
  result.add("YOUR UNITS AND EVERY LEGAL ORDER:\n" &
    sim.legalOrderText(power, exampleOrders) & "\n\n")
  result.add("UNITS YOU COULD BRIBE THIS SEASON:\n" &
    sim.bribeMenuText(power) & "\n\n")
  result.add("YOUR NOTES:\n" &
    (if sim.notes[seat].len > 0: sim.notes[seat] else: "(none)") & "\n\n")
  result.add(operatorBlock(prompt))
  result.add("Example reply:\n" &
    "{\"orders\":" & $(%exampleOrders) & ",\"spend\":[]" &
    buildsField & ",\"notes\":\"\u2026\"}\n" &
    "- orders: one string per unit you own, copied verbatim from YOUR UNITS above " &
    "([] only if you have no units).\n" &
    "- spend: optional (default []), <= " & $MaxSpendEntries & " entries of " &
    "{\"action\":\"gift|bribe_disband|bribe_buy|defend|assassinate\"," &
    "\"target\":\"<POWER or unit like A ROM>\",\"amount\":<int>} " &
    "Omit the entry to spend nothing. Every entry spends a positive integer amount. " &
    "(target is an exact power name VENICE|MILAN|FLORENCE|PAPACY|NAPLES|TURK for gift/assassinate, " &
    "an enemy unit for bribe_*, or your own unit for defend; assassinate amount is " &
    $AssassinMin & ".." & $AssassinMax & ").\n" &
    (if sim.season == seAutumn:
      "- builds: optional (default []), <= " & $MaxBuilds & " entries like \"A VEN\" or \"F PAL\" (" &
      $BuildCost & " ducats each this Winter in vacant owned cities; fleets coastal only).\n"
     else: "") &
    "- notes: optional private memory for next phase (<= " & $MaxNotesLen & " chars).")

# ---- Reply parsing ----------------------------------------------------------

proc extractJsonObject*(text: string): JsonNode =
  ## Parses a single JSON object from a model response, accepting an optional
  ## UTF-8 BOM and an optional single outer Markdown JSON fence (` ```json ` or
  ## ` ``` `). Leading or trailing prose outside the object/fence is rejected.
  var body = strutils.strip(text)
  if body.len >= 3 and body[0 .. 2] == "\xEF\xBB\xBF":
    body = strutils.strip(body[3 .. ^1])
  if body.startsWith("```"):
    let firstBreak = body.find('\n')
    if firstBreak < 0:
      raise newException(CogiavelliError, "malformed markdown fence in response")
    let fenceHeader = body[3 ..< firstBreak].strip().toLowerAscii()
    if fenceHeader.len > 0 and fenceHeader != "json":
      raise newException(CogiavelliError,
        "unsupported markdown fence language: " & fenceHeader)
    if not body.endsWith("```"):
      raise newException(CogiavelliError,
        "trailing text or unclosed markdown fence in response")
    body = strutils.strip(body[firstBreak + 1 .. ^4])
  if body.len == 0 or body[0] != '{' or body[^1] != '}':
    let head = cleanText(body.replace("\n", " "), 160)
    raise newException(CogiavelliError,
      "response must be a single JSON object: " & head)
  try:
    result = parseJson(body)
  except CatchableError as error:
    let head = cleanText(body.replace("\n", " "), 160)
    raise newException(CogiavelliError,
      "invalid JSON object (" & error.msg & "): " & head)
  if result.kind != JObject:
    raise newException(CogiavelliError, "JSON response must be an object")

proc parsePress*(sim: Sim, seat: int, payload: JsonNode): Decision =
  ## Strict press parser: optional fields (`letters`, `pledges`, `notes`, and
  ## `broadcast` when `letters` is present) take documented empty defaults,
  ## while malformed types, illegal targets, duplicate recipients, or excess
  ## entries are rejected.
  if payload.kind != JObject:
    raise newException(CogiavelliError, "press reply is not a JSON object")
  let hasBroadcast = payload.hasKey("broadcast")
  let hasLetters = payload.hasKey("letters")
  if not hasBroadcast and not hasLetters:
    raise newException(CogiavelliError,
      "press reply must include broadcast or letters")
  if hasBroadcast:
    if payload["broadcast"].kind != JString:
      raise newException(CogiavelliError, "press broadcast must be a string")
    result.broadcast = cleanText(payload["broadcast"].getStr(), MaxBroadcastLen)
  let power = sim.powerOf[seat]
  if hasLetters:
    let lettersNode = payload["letters"]
    if lettersNode.kind != JArray:
      raise newException(CogiavelliError, "press letters must be an array")
    if lettersNode.len > MaxLetters:
      raise newException(CogiavelliError,
        "too many letters (max " & $MaxLetters & ")")
    var seenTargets: seq[int]
    for entry in lettersNode:
      if entry.kind != JObject:
        raise newException(CogiavelliError, "each letter must be a JSON object")
      if not entry.hasKey("to") or entry["to"].kind != JString:
        raise newException(CogiavelliError, "letter requires string field 'to'")
      if not entry.hasKey("text") or entry["text"].kind != JString:
        raise newException(CogiavelliError, "letter requires string field 'text'")
      let target = powerIndex(cleanText(entry["to"].getStr(), MaxTargetLen))
      if target < 0 or target == power:
        raise newException(CogiavelliError,
          "invalid letter target: " & entry["to"].getStr())
      if target in seenTargets:
        raise newException(CogiavelliError,
          "duplicate letter target: " & PowerNames[target])
      seenTargets.add(target)
      result.letters.add(Letter(fromPower: power, toPower: target,
        text: cleanText(entry["text"].getStr(), MaxLetterLen), public: false))
  if payload.hasKey("pledges"):
    let pledgesNode = payload["pledges"]
    if pledgesNode.kind != JArray:
      raise newException(CogiavelliError, "press pledges must be an array")
    if pledgesNode.len > MaxPledges:
      raise newException(CogiavelliError,
        "too many pledges (max " & $MaxPledges & ")")
    for entry in pledgesNode:
      if entry.kind != JObject:
        raise newException(CogiavelliError, "each pledge must be a JSON object")
      if not entry.hasKey("kind") or entry["kind"].kind != JString:
        raise newException(CogiavelliError, "pledge requires string field 'kind'")
      var kind: PledgeKind
      try:
        kind = parseEnum[PledgeKind](
          entry["kind"].getStr().strip().toLowerAscii())
      except ValueError:
        raise newException(CogiavelliError,
          "invalid pledge kind: " & entry["kind"].getStr())
      var target = -1
      if entry.hasKey("to"):
        if entry["to"].kind != JString:
          raise newException(CogiavelliError, "pledge 'to' must be a string")
        let toStr = entry["to"].getStr().strip().toUpperAscii()
        if toStr.len > 0 and toStr != "ALL":
          target = powerIndex(cleanText(toStr, MaxTargetLen))
          if target < 0 or target == power:
            raise newException(CogiavelliError,
              "invalid pledge target: " & entry["to"].getStr())
      var province = -1
      if kind == plKeepout:
        if not entry.hasKey("province") or entry["province"].kind != JString:
          raise newException(CogiavelliError,
            "keepout pledge requires string field 'province'")
        province = provinceByCode(cleanText(entry["province"].getStr(), 8))
        if province < 0 or province >= NumLand:
          raise newException(CogiavelliError,
            "invalid keepout province: " & entry["province"].getStr())
      else:
        if target < 0 or target == power:
          raise newException(CogiavelliError,
            $kind & " pledge requires a valid rival power in 'to'")
      result.pledges.add(Pledge(fromPower: power, toPower: target, kind: kind,
        province: province))
  if payload.hasKey("notes"):
    if payload["notes"].kind != JString:
      raise newException(CogiavelliError, "press notes must be a string")
    result.notes = cleanText(payload["notes"].getStr(), MaxNotesLen)

proc parseSpendEntry(sim: Sim, power: int, node: JsonNode): SpendEntry =
  if node.kind != JObject:
    raise newException(CogiavelliError, "each spend entry must be a JSON object")
  if not node.hasKey("action") or node["action"].kind != JString:
    raise newException(CogiavelliError, "spend entry requires string field 'action'")
  var kind: SpendKind
  try:
    kind = parseEnum[SpendKind](node["action"].getStr().strip().toLowerAscii())
  except ValueError:
    raise newException(CogiavelliError,
      "unknown spend action: " & node["action"].getStr())
  if not node.hasKey("amount") or node["amount"].kind != JInt:
    raise newException(CogiavelliError, "spend entry requires integer field 'amount'")
  let amount = node["amount"].getInt()
  if amount < 1 or amount > 999:
    raise newException(CogiavelliError, "spend amount out of range: " & $amount)
  if kind == spAssassinate and (amount < AssassinMin or amount > AssassinMax):
    raise newException(CogiavelliError,
      "assassinate amount must be between " & $AssassinMin & " and " & $AssassinMax)
  if not node.hasKey("target") or node["target"].kind != JString:
    raise newException(CogiavelliError, "spend entry requires string field 'target'")
  let target = cleanText(node["target"].getStr(), MaxTargetLen)
  result = SpendEntry(power: power, kind: kind, targetPower: -1,
    targetProvince: -1, amount: amount)
  case kind
  of spGift, spAssassinate:
    result.targetPower = powerIndex(target)
    if result.targetPower < 0 or result.targetPower == power:
      raise newException(CogiavelliError,
        "invalid " & $kind & " target power: " & target)
  of spBribeDisband, spBribeBuy:
    let province = parseUnitRef(sim.board, target)
    if province < 0:
      raise newException(CogiavelliError,
        "invalid " & $kind & " target unit: " & target)
    let unit = sim.board.unitAt(province)
    if unit.power == power:
      raise newException(CogiavelliError,
        "cannot bribe own unit: " & target)
    result.targetProvince = province
    result.targetPower = unit.power
    result.targetUnit = unitText(unit)
  of spDefend:
    let province = parseUnitRef(sim.board, target)
    if province < 0:
      raise newException(CogiavelliError,
        "invalid defend target unit: " & target)
    let unit = sim.board.unitAt(province)
    if unit.power != power:
      raise newException(CogiavelliError,
        "cannot defend foreign unit: " & target)
    result.targetProvince = province
    result.targetPower = unit.power
    result.targetUnit = unitText(unit)

proc parseOrdersReply*(sim: Sim, seat: int, payload: JsonNode): Decision =
  if payload.kind != JObject:
    raise newException(CogiavelliError, "orders reply is not a JSON object")
  if not payload.hasKey("orders") or payload["orders"].kind != JArray:
    raise newException(CogiavelliError, "orders reply must include an orders array")
  let ordersNode = payload["orders"]
  if ordersNode.len > MaxOrders:
    raise newException(CogiavelliError,
      "too many orders (max " & $MaxOrders & ")")
  let power = sim.powerOf[seat]
  var claimed: array[NumAreas, bool]
  for entry in ordersNode:
    if entry.kind != JString:
      raise newException(CogiavelliError, "every order entry must be a string")
    let raw = strutils.strip(entry.getStr())
    var order = parseOrder(sim.board, power, raw)
    checkLegality(sim.board, order)
    if order.illegal:
      raise newException(CogiavelliError,
        "illegal order '" & raw & "': " & order.why)
    if entry.getStr() notin legalOrders(sim.board, order.unit):
      raise newException(CogiavelliError, "copy the listed order for " & unitText(sim.board.unitAt(order.unit)))
    if claimed[order.unit]:
      raise newException(CogiavelliError,
        "duplicate order for unit at " & Provinces[order.unit].code)
    claimed[order.unit] = true
    result.orders.add(raw)
  for unit in sim.myUnits(power):
    if not claimed[unit.province]:
      raise newException(CogiavelliError,
        "missing order for unit " & unitText(unit))
  if payload.hasKey("spend"):
    let spendNode = payload["spend"]
    if spendNode.kind != JArray:
      raise newException(CogiavelliError, "spend must be an array")
    if spendNode.len > MaxSpendEntries:
      raise newException(CogiavelliError,
        "too many spend entries (max " & $MaxSpendEntries & ")")
    for entry in spendNode:
      result.spend.add(parseSpendEntry(sim, power, entry))
  if payload.hasKey("builds"):
    let buildsNode = payload["builds"]
    if buildsNode.kind != JArray:
      raise newException(CogiavelliError, "builds must be an array")
    if buildsNode.len > MaxBuilds:
      raise newException(CogiavelliError,
        "too many builds (max " & $MaxBuilds & ")")
    if sim.season != seAutumn and buildsNode.len > 0:
      raise newException(CogiavelliError, "builds are only allowed in Autumn")
    for entry in buildsNode:
      if entry.kind != JString:
        raise newException(CogiavelliError, "every build entry must be a string")
      let raw = strutils.strip(entry.getStr())
      let tokens = strutils.splitWhitespace(raw.toUpperAscii())
      if tokens.len != 2 or tokens[0] notin ["A", "F"]:
        raise newException(CogiavelliError, "invalid build format: " & raw)
      let province = provinceByCode(tokens[1])
      if province < 0 or not isCity(province):
        raise newException(CogiavelliError, "build target is not a city: " & raw)
      if tokens[0] == "F" and not isCoastal(province):
        raise newException(CogiavelliError, "fleet build must be in a coastal city: " & raw)
      result.builds.add(tokens[0] & " " & Provinces[province].code)
  if payload.hasKey("notes"):
    if payload["notes"].kind != JString:
      raise newException(CogiavelliError, "orders notes must be a string")
    result.notes = cleanText(payload["notes"].getStr(), MaxNotesLen)

proc decisionReply*(decision: Decision, phase: PhaseKind): JsonNode =
  if phase == phPress:
    var letters = newJArray()
    for letter in decision.letters:
      letters.add(%*{"to": PowerNames[letter.toPower], "text": letter.text})
    var pledges = newJArray()
    for pledge in decision.pledges:
      pledges.add(%*{"kind": $pledge.kind,
        "to": (if pledge.toPower >= 0: PowerNames[pledge.toPower] else: ""),
        "province": (if pledge.province >= 0: Provinces[pledge.province].code else: "")})
    %*{"broadcast": decision.broadcast, "letters": letters,
      "pledges": pledges, "notes": decision.notes}
  else:
    var spend = newJArray()
    for entry in decision.spend:
      let target = if entry.targetUnit.len > 0: entry.targetUnit
        elif entry.targetPower >= 0: PowerNames[entry.targetPower] else: ""
      spend.add(%*{"action": $entry.kind, "target": target, "amount": entry.amount})
    %*{"orders": decision.orders, "spend": spend,
      "builds": decision.builds, "notes": decision.notes}

proc executedReply*(event: GameEvent): JsonNode =
  ## The engine's accepted submission, including repaired orders and private press.
  doAssert event.kind in {evPress, evOrders}
  var decision = Decision(broadcast: event.broadcast, pledges: event.pledges,
    orders: event.orders, spend: event.entries, builds: event.buildTexts, notes: event.text)
  for letter in event.letters:
    if not letter.public:
      decision.letters.add(letter)
  decision.decisionReply(if event.kind == evPress: phPress else: phOrders)

# ---- Transport --------------------------------------------------------------

proc requestFor(client: LlmClient, sim: Sim, phase: PhaseKind, system, user: string, slot: int):
    tuple[url: string, headers: HttpHeaders, body: string] =
  var body = %*{
    "max_tokens": client.maxOutputTokens,
    "system": system,
    "messages": [{"role": "user", "content": user}]
  }
  var headers: HttpHeaders
  if client.transport == ltSidecar and slot >= 0:
    headers["X-Coworld-Player-Slot"] = $slot
  headers["content-type"] = "application/json"
  if client.transport == ltBedrock:
    body["anthropic_version"] = %BedrockAnthropicVersion
    if client.bedrockToken.len > 0:
      headers["authorization"] = "Bearer " & client.bedrockToken
    result.url = client.bedrockUrl()
  elif client.transport == ltSidecar:
    body["model"] = %client.model
    if client.model == "anthropic/claude-haiku-5.5":
      body["thinking"] = %*{"type": "disabled"}
      if phase == phPress:
        var rivals: seq[string]
        for power in 0 ..< Powers:
          if power != sim.powerOf[slot]: rivals.add(PowerNames[power])
        let letter = %*{"type": "object", "additionalProperties": false, "required": ["to", "text"],
          "properties": {"to": {"type": "string", "enum": rivals}, "text": {"type": "string"}}}
        let pledge = %*{"type": "object", "additionalProperties": false, "required": ["kind"],
          "properties": {"kind": {"type": "string", "enum": ["peace", "support", "keepout"]},
            "to": {"type": "string"}, "province": {"type": "string"}}}
        let schema = %*{"type": "object", "additionalProperties": false, "required": ["broadcast"],
          "properties": {"broadcast": {"type": "string"}, "letters": {"type": "array",
            "items": letter, "maxItems": MaxLetters}, "pledges": {"type": "array",
            "items": pledge, "maxItems": MaxPledges}, "notes": {"type": "string"}}}
        body["output_config"] = %*{"format": {"type": "json_schema", "schema": schema}}
      else:
        var orders: seq[string]
        for unit in sim.myUnits(sim.powerOf[slot]):
          orders.add(legalOrders(sim.board, unit.province))
        var rivals, ownUnits, foreignUnits: seq[string]
        for power in 0 ..< Powers:
          if power != sim.powerOf[slot]: rivals.add(PowerNames[power])
        for unit in sim.board.units:
          if unit.power == sim.powerOf[slot]: ownUnits.add(unitText(unit))
          else: foreignUnits.add(unitText(unit))
        var spends = newJArray()
        for kind in SpendKind:
          let targets = case kind
            of spGift, spAssassinate: rivals
            of spBribeDisband, spBribeBuy: foreignUnits
            of spDefend: ownUnits
          if targets.len == 0: continue
          let lo = if kind == spAssassinate: AssassinMin else: 1
          let hi = if kind == spAssassinate: AssassinMax else: 999
          spends.add(%*{"type": "object", "additionalProperties": false,
            "required": ["action", "target", "amount"], "properties": {
              "action": {"type": "string", "enum": [$kind]},
              "target": {"type": "string", "enum": targets},
              "amount": {"type": "integer", "minimum": lo, "maximum": hi}}})
        var item = %*{"type": "string"}
        if orders.len > 0: item["enum"] = %orders
        let schema = %*{"type": "object", "additionalProperties": false, "required": ["orders"],
          "properties": {"orders": {"type": "array", "items": item},
            "spend": {"type": "array", "maxItems": MaxSpendEntries, "items": {"anyOf": spends}},
            "builds": {"type": "array", "items": {"type": "string"}}, "notes": {"type": "string"}}}
        body["output_config"] = %*{"format": {"type": "json_schema", "schema": schema}}
    headers["anthropic-version"] = AnthropicVersion
    result.url = client.sidecarEndpoint & "/v1/messages"
  else:
    body["model"] = %client.model
    ## Only the Claude 5 / Opus tiers accept an effort setting; Haiku 4.5
    ## rejects the whole request with a 400 if it is present.
    if "haiku" notin client.model and "4-5" notin client.model:
      body["output_config"] = %*{"effort": "low"}
    headers["x-api-key"] = client.apiKey
    headers["anthropic-version"] = AnthropicVersion
    result.url = AnthropicUrl
  result.headers = headers
  result.body = $body

proc nativePayload(response: Response, error, url: string): JsonNode =
  if error.len > 0:
    raise newException(CogiavelliError, "llm transport: " & error)
  if response.code == 401 or response.code == 403:
    let detail = response.body[0 .. min(response.body.high, 400)]
    raise newException(CogiavelliError,
      "llm auth failed (" & $response.code & ") at " & url & ": " & detail)
  if response.code == 429:
    let detail = response.body[0 .. min(response.body.high, 300)]
    raise newException(CogiavelliError, "llm throttled (429): " & detail)
  if response.code < 200 or response.code >= 300:
    raise newException(CogiavelliError, "anthropic error " & $response.code &
      ": " & response.body[0 .. min(response.body.high, 300)])
  result = parseJson(response.body)

proc textOf(payload: JsonNode): string =
  if payload{"content"}.isNil or payload{"content"}.kind != JArray:
    raise newException(CogiavelliError, "missing native content array")
  for contentBlock in payload["content"]:
    if contentBlock{"type"}.getStr() == "text":
      result.add(contentBlock{"text"}.getStr())

proc modelFailure(sim: Sim, seat: int, phase: PhaseKind,
    kind: FailureKind, reason, rawResponse: string): ref ModelDecisionError =
  result = newException(ModelDecisionError,
    "model decision failed for seat " & $seat & " (" &
    PowerNames[sim.powerOf[seat]] & ") in " & $phase & ": " & reason)
  result.kind = kind
  result.seat = seat
  result.power = PowerNames[sim.powerOf[seat]]
  result.phase = phase
  result.reason = reason
  result.rawResponse = rawResponse

proc decideAll*(
  client: LlmClient,
  selection: PromptSelection,
  sim: Sim,
  phase: PhaseKind,
  seats: seq[int],
  prompts: seq[string],
  scripted: seq[ScriptKind]
): seq[Decision] =
  ## One decision per seat in `seats`, in order, from ONE parallel batch.
  ## Explicitly scripted seats run deterministically without an LLM.
  ## Non-scripted model seats require an LLM transport and raise
  ## `ModelDecisionError` on failure instead of substituting a scripted action.
  let capture = getEnv(CogameSaveTrajectoryUriEnv).len > 0
  if capture: client.nativeAttempts = newSeq[seq[DecisionAttempt]](Seats)
  result = newSeq[Decision](seats.len)
  var batch: RequestBatch
  var modelIndices: seq[int]
  let started = epochTime()
  for index, seat in seats:
    if scripted[seat] != skNone:
      result[index] = scriptedAction(sim, seat, scripted[seat], phase)
      continue
    if client.transport == ltNone:
      raise modelFailure(sim, seat, phase, episodeInconclusive,
        "no LLM transport configured for non-scripted seat", "")
    let user = if phase == phPress: pressPrompt(sim, seat, prompts[seat])
               else: ordersPrompt(sim, seat, prompts[seat])
    let request = client.requestFor(sim, phase, systemPrompt(sim, seat, selection), user, seat)
    modelIndices.add(index)
    batch.post(request.url, request.headers, request.body, $seat)
    if capture:
      client.nativeAttempts[seat].add(nativeAttempt(sim.config.players[seat].name,
        sim.events.len, seat, request.body))
  if batch.len == 0: return
  let responses = client.curl.makeRequests(batch, client.timeoutSeconds)
  let latency = int((epochTime() - started) * 1000.0)
  var failure: ref ModelDecisionError
  for position, reply in responses:
    let index = modelIndices[position]
    let seat = seats[index]
    template evidence: untyped = client.nativeAttempts[seat][0]
    var raw = reply.response.body
    try:
      if capture: evidence.receiveNativeResponse(reply.response, latency)
      let envelope = nativePayload(reply.response, reply.error, batch[position].url)
      if capture: evidence.recordNativeMetadata(envelope)
      raw = textOf(envelope)
      if capture: evidence.response = %raw
      if envelope{"stop_reason"}.getStr() == "refusal":
        raise newException(CogiavelliError, "anthropic refusal")
      if envelope{"stop_reason"}.getStr() == "max_tokens" and '{' notin raw:
        raise newException(CogiavelliError, "reply cut off at max_tokens before " &
          "any JSON: " & raw[0 .. min(raw.high, 160)].replace("\n", " "))
      let payload = extractJsonObject(raw)
      result[index] = if phase == phPress: parsePress(sim, seat, payload)
                      else: parseOrdersReply(sim, seat, payload)
      if capture:
        evidence.parsedAction = result[index].decisionReply(phase)
        # Fill only schema-optional omissions in this comparison. Keep the
        # original response and request unchanged; repairs still fail equality.
        var candidate = copy(payload)
        let defaults = if phase == phPress:
          %*{"broadcast": "", "letters": [], "pledges": [], "notes": ""}
          else: %*{"spend": [], "builds": [], "notes": ""}
        for key, value in defaults:
          if not candidate.hasKey(key): candidate[key] = value
        if phase == phPress and candidate["pledges"].kind == JArray:
          for pledge in candidate["pledges"]:
            if pledge.kind == JObject:
              if not pledge.hasKey("province"): pledge["province"] = %""
              if not pledge.hasKey("to"): pledge["to"] = %""
        evidence.accepted = candidate == evidence.parsedAction
        if not evidence.accepted:
          evidence.rejectionReason = some("native parser normalized the proposal")
    except CatchableError as error:
      if capture: evidence.rejectionReason = some(error.msg)
      if failure.isNil:
        let kind = if reply.error.len > 0 or reply.response.code notin 200..299:
          episodeInconclusive
        else: playerError
        failure = modelFailure(sim, seat, phase, kind, error.msg, raw)
  if not failure.isNil: raise failure
