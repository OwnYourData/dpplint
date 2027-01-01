# Runs the passport criteria of dpp-criteria against one passport.
#
# Criteria with check.type shacl are validated through the SOyA web-cli:
# acquire and validate against the structure named in the criterion. A result
# belongs to a criterion when its message starts with "[<criterion ID>]".
# Criteria with check.type resolve request the product identifier itself and
# therefore need one (GET /api/v1/validate/<product identifier>). Criteria with
# check.type did hand the DIDs of the passport to didlint. Criteria with
# check.type proof verify an integrity proof in the passport; criteria with
# check.type links check the related resources it links to; criteria with
# check.type html check the HTML view of the passport (needs a product
# identifier, like resolve); criteria with check.type element_ids check that
# the elementIds of the passport are unique (in the compressed serialization
# on `source`, the passport as delivered: the bytes of the response or of the
# posted body); criteria with check.type json_schema validate the passport
# against JSON Schemas of an artifact set baked into the image; criteria with
# check.type registry check what the EU DPP registry requires of the passport
# it retrieves (release manifests of an artifact set, redirects, size,
# default serialization, product identifier).
#
# If the product identifier answers in the compressed serialization and the
# full one is delivered with representation=full (`full`, PassportFetcher),
# the integrity binding, the related resources (links) and the elementIds are
# checked on the full serialization; all other criteria on the passport as
# delivered without a parameter.
#
# Results of json_schema and registry criteria name the artifact sets they
# checked against (`artifacts`); the report lists them for the passport under
# `checkedAgainst` (CheckedAgainst), next to what the image checks against.
#
# A check ends within its time limit (CheckDeadline): a criterion whose
# requests are cut off by it, or that would need a request after it, is
# reported as skipped (not_evaluated) with the reason; the results reached
# before stay, and `timeLimit` and `notices` say that the limit was reached.
class PassportLinter
  SH = "http://www.w3.org/ns/shacl#".freeze
  REASON_CODES = %w[not_applicable not_implemented no_evidence needs_credentials not_sent unreachable not_evaluated].freeze

  def initialize(catalogue: CriteriaCatalogue.new, deadline: CheckDeadline.new, web_cli: SoyaWebCli.new(deadline: deadline),
                 resolver: HttpResolver.new(deadline: deadline), didlint: Didlint.new(deadline: deadline),
                 nu_checker: NuChecker.new(deadline: deadline))
    @catalogue = catalogue
    @deadline = deadline
    @web_cli = web_cli
    @resolver = resolver
    @didlint = didlint
    @nu_checker = nu_checker
  end

  def run(passport:, product_id: nil, retrieval: nil, jws: nil, jws_only: false, raw: nil, jws_unchecked: nil, source: nil, full: nil)
    @product_id = product_id
    @raw = raw
    @full = full
    @source = source || raw
    @jws = jws
    @jws_only = jws_only
    @jws_unchecked = jws_unchecked
    reports = {}
    criteria = @catalogue.passport_criteria.map do |c|
      within_time_limit(c, passport, reports).merge(status: c["status"], counted: c["status"] == "active")
    end
    active, proposed = criteria.partition { |c| c[:counted] }
    {
      productId: product_id || passport&.dig("uniqueProductIdentifier"),
      retrieval: retrieval,
      summary: summary(active).merge(proposed_not_counted: summary(proposed.select { |c| c[:status] == "proposed" })),
      criteria: criteria,
      notice: "Results of automated checks only. They are no certification and establish no presumption of conformity.",
      notices: SoyaContext.new.notices(reports.reject { |_, r| r[:error] }.keys) + time_limit_notices(criteria),
      timeLimit: { seconds: @deadline.seconds, reached: @deadline.hit? },
      "dpp-criteria": Rails.configuration.x.dpplint.criteria_ref,
      checkedAgainst: CheckedAgainst.current.to_api(criteria.flat_map { |c| Array(c[:artifacts]) })
    }
  end

  private

  # Only criteria with status active count in "N of M" (CRITERIA-FORMAT.md,
  # "Results"); proposed criteria are summarised separately and not counted.
  # passed and warning count as passed, skipped is not counted;
  # skipped_by_reason counts the skipped criteria per reason_code.
  def summary(criteria)
    counted = criteria.select { |c| %w[passed warning failed].include?(c[:result]) }
    passed = counted.count { |c| c[:result] != "failed" }
    {
      text: "#{passed} of #{counted.size} automated checks passed",
      passed: passed,
      failed: counted.size - passed,
      warnings: criteria.count { |c| c[:result] == "warning" },
      skipped: criteria.count { |c| c[:result] == "skipped" },
      skipped_by_reason: REASON_CODES.to_h { |code| [code, criteria.count { |c| c[:reason_code] == code }] }.reject { |_, n| n.zero? }
    }
  end

  # A criterion cut off by the time limit is skipped (not_evaluated); what it
  # had found is not kept, because it is incomplete.
  def within_time_limit(criterion, passport, reports)
    evaluate(criterion, passport, reports)
  rescue CheckDeadline::Reached => e
    skip(base_for(criterion), e.message, "not_evaluated")
  end

  def time_limit_notices(criteria)
    return [] unless @deadline.hit?

    cut = criteria.count { |c| c[:reason].to_s.include?(@deadline.reason) }
    ["The time limit of the check was reached (#{@deadline.seconds.round(1).to_s.delete_suffix('.0')} s); " \
     "#{cut} #{cut == 1 ? 'criterion was' : 'criteria were'} not evaluated in time."]
  end

  def base_for(criterion)
    base = { id: criterion["id"], title: criterion["title"], level: criterion["level"] }
    url = @catalogue.description_url(criterion["id"])
    base[:description_url] = url if url
    base
  end

  # A skipped result with its reason and reason_code ("Results" in CRITERIA-FORMAT.md).
  def skip(base, reason, code)
    raise ArgumentError, "unknown reason_code #{code}" unless REASON_CODES.include?(code)

    base.merge(result: "skipped", reason: reason, reason_code: code)
  end

  def evaluate(criterion, passport, reports)
    base = base_for(criterion)
    check = criterion["check"] || {}

    return resolve(base, check) if check["type"] == "resolve"
    return html(base, check) if check["type"] == "html"
    unless %w[shacl did proof links element_ids json_schema registry].include?(check["type"])
      return skip(base, "check type #{check['type']} is not implemented in this version", "not_evaluated")
    end
    return skip(base, "passport could not be retrieved", "not_evaluated") if passport.nil?
    if (problem = AppliesIf.problem(criterion["applies_if"]))
      return skip(base, problem, "not_evaluated")
    end
    if criterion["applies_if"] && !AppliesIf.holds?(criterion["applies_if"], passport)
      return skip(base, "condition not met", "not_applicable")
    end
    return did(base, check, passport) if check["type"] == "did"
    return proof(base, check, passport) if check["type"] == "proof"
    return links(base, check, passport) if check["type"] == "links"
    return element_ids(base, check, passport) if check["type"] == "element_ids"
    return json_schema(base, check, passport) if check["type"] == "json_schema"
    return registry(base, check, passport) if check["type"] == "registry"

    return skip(base, "no shapes available for #{check['shapes_select']}", "not_evaluated") unless check["structure"]

    report = (reports[check["structure"]] ||= validate(check["structure"], passport))
    return skip(base, report[:error], "not_evaluated") if report[:error]

    own = report[:results].select { |r| r[:message].start_with?("[#{criterion['id']}]") }
    messages = own.map { |r| { severity: r[:severity], message: r[:message].delete_prefix("[#{criterion['id']}]").strip } }
    base.merge(result: result_for(messages), messages: messages)
  end

  def resolve(base, check)
    return skip(base, "rated by dpp-validator from its daily runs", "not_evaluated") if check["history"]
    return skip(base, "needs a product identifier", "not_evaluated") if @product_id.blank?

    resolve_check = ResolveCheck.new(check, @product_id, @resolver)
    if (keys = resolve_check.unsupported).any?
      return skip(base, "expect #{keys.join(', ')} is not evaluated for check type resolve in this version", "not_evaluated")
    end
    if (problem = resolve_check.pattern_problem)
      return skip(base, problem, "not_evaluated")
    end

    messages = resolve_check.messages
    base.merge(result: result_for(messages), messages: messages)
  end

  def html(base, check)
    return skip(base, "needs a product identifier", "not_evaluated") if @product_id.blank?

    outcome = HtmlCheck.new(check, @product_id, @resolver, nu_checker: @nu_checker).outcome
    return skip(base, outcome.skipped, outcome.code) if outcome.skipped

    base.merge(result: result_for(outcome.messages), messages: outcome.messages)
  end

  def did(base, check, passport)
    did_check = DidCheck.new(check, passport, didlint: @didlint, resolver: @resolver)
    return skip(base, "no DID in #{check['paths'].join(', ')}", "not_applicable") if did_check.dids.empty?

    messages = did_check.messages
    base.merge(result: result_for(messages), messages: messages)
  rescue Didlint::Unavailable => e
    skip(base, e.message, "not_evaluated")
  end

  def proof(base, check, passport)
    return skip(base, @jws_unchecked, "not_evaluated") if @jws_unchecked

    outcome = ProofCheck.new(check, passport, raw: @raw, jws: @jws, jws_only: @jws_only, full: @full, didlint: @didlint,
                             resolver: @resolver).outcome
    return skip(base, outcome.skipped, outcome.code) if outcome.skipped

    base.merge(result: result_for(outcome.messages), messages: outcome.messages)
  rescue Didlint::Unavailable => e
    skip(base, e.message, "not_evaluated")
  end

  def element_ids(base, check, passport)
    outcome = if @full then ElementIdsCheck.new(check, @full.json, source: @full.raw).outcome
              else ElementIdsCheck.new(check, passport, source: @source).outcome
              end
    return skip(base, outcome.skipped, outcome.code) if outcome.skipped

    base.merge(result: result_for(outcome.messages), messages: outcome.messages)
  end

  def json_schema(base, check, passport)
    outcome = JsonSchemaCheck.new(check, passport).outcome
    return skip(base, outcome.skipped, outcome.code) if outcome.skipped

    base.merge(result: result_for(outcome.messages), messages: outcome.messages, artifacts: outcome.artifacts)
  end

  def registry(base, check, passport)
    outcome = RegistryCheck.new(check, passport, product_id: @product_id, resolver: @resolver).outcome
    return skip(base, outcome.skipped, outcome.code) if outcome.skipped

    result = base.merge(result: result_for(outcome.messages), messages: outcome.messages)
    outcome.artifacts.present? ? result.merge(artifacts: outcome.artifacts) : result
  end

  def links(base, check, passport)
    links_check = LinksCheck.new(check, @full&.json || passport, resolver: @resolver)
    return skip(base, "no #{check['element_type']} elements", "not_applicable") if links_check.resources.empty?

    messages = links_check.messages
    base.merge(result: result_for(messages), messages: messages)
  end

  # failed if a check with severity error (a violation) fails, otherwise
  # warning if a check with severity warning fails, otherwise passed.
  def result_for(messages)
    if messages.any? { |m| m[:severity] == "violation" } then "failed"
    elsif messages.any? then "warning"
    else "passed"
    end
  end

  def validate(structure, passport)
    unless File.file?(File.join(Rails.configuration.x.dpplint.structures_dir, structure))
      return { error: "SOyA structure #{structure} is not part of this image (dpp-criteria #{Rails.configuration.x.dpplint.criteria_ref}); " \
                      "dpplint does not fetch structures from SOyA when it checks a passport" }
    end

    data = @web_cli.validate(structure, @web_cli.acquire(structure, passport))
    missing = Array(data["classChecks"]).map { |c| "#{c['message']}: #{c['name']}" }
    return { error: missing.join("; ") } if missing.any?

    results = Array(data["results"]).map do |r|
      { severity: r.dig("severity", "value").to_s.delete_prefix(SH).downcase,
        message: Array.wrap(r["message"]).first&.dig("value").to_s }
    end
    { results: results }
  rescue SoyaWebCli::Error => e
    { error: e.message }
  end
end
