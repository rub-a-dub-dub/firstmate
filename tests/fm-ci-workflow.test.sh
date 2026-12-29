#!/usr/bin/env bash
# Contract tests for .github/workflows/ci.yml's runner-spend safeguards.
#
# Origin: the 2026-09-12 GitHub Actions starvation incident. firstmate CI had no
# concurrency deduplication, so every superseded PR head kept its full job
# fan-out, and four jobs carried no timeout at all. These tests hold both
# safeguards: PR runs supersede within one PR while main pushes are never
# cancelled, and every CI job carries a finite hang tripwire drawn from the
# four-tier timeout policy that docs/fm-test-portable-shards.md "Timeouts"
# owns (fast, normal, serial shard, heavy), so no job drifts back to a one-off number.
#
# They also hold the outside pull request gate the maintainer approved in
# DOP-167 (keep public CI within GitHub's 40-job limit): a PR from an author
# without write access runs only the quick checks and a failing Full suite
# verdict until the full-ci label is added, the label and later pushes run the
# whole suite, and any other label neither starts nor cancels a run.
#
# They also hold the fork opt-out: the repository variables FM_CI_SKIP_PUSH and
# FM_CI_SKIP_MACOS let a fork skip the push run and the macOS job through a
# job-level condition, while with neither set every job runs exactly as before.
#
# The workflow is parsed as YAML and its concurrency and job-level `if`
# expressions are resolved against simulated pull_request and push contexts,
# so the assertions describe what GitHub would do, not how the file happens
# to be spelled.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CI_WORKFLOW="$ROOT/.github/workflows/ci.yml"

assert_present "$CI_WORKFLOW" ".github/workflows/ci.yml is missing"
command -v ruby >/dev/null 2>&1 \
  || fail "ruby is required to parse .github/workflows/ci.yml as YAML"

# Evaluate the subset of GitHub's expression language that ci.yml uses -
# string literals, context lookups (including object filters such as
# labels.*.name, simulated as arrays), the status functions, contains(), !,
# ==, !=, &&, ||, and parentheses - against a simulated context hash, following the
# documented operator precedence, the case-insensitive string comparison, and
# the `a || b` fallback that returns the first truthy operand rather than a
# boolean. The status functions read the simulated outcome of the needed jobs
# from the context key "needs.status" (success, failure, or cancelled), which
# defaults to success. Each ruby -e below prepends this so every resolver shares one
# evaluator.
# shellcheck disable=SC2016  # the ${{ }} below is Ruby text, not a shell expansion
EXPRESSION_RUBY='
require "strscan"
class Expression
  def self.evaluate(source, context)
    new(source, context).parse
  end

  STATUS_FUNCTIONS = %w[always() success() failure() cancelled()].freeze

  # A job or step `if` is a bare expression or one wrapped in ${{ }}, an
  # absent condition means the job runs, and a condition that calls no status
  # function gets the implicit success() check GitHub documents.
  def self.condition(raw, context)
    source = raw.to_s.strip
    source = Regexp.last_match(1) if source =~ /\A\$\{\{(.*)\}\}\z/m
    source = "success()" if source.empty?
    source = "success() && (#{source})" unless new(source, context).status_check?
    truthy?(evaluate(source, context))
  end

  # A result is truthy unless it is false, nil, or the empty string.
  def self.truthy?(value)
    value != false && !value.nil? && value != ""
  end

  def initialize(source, context)
    @context = context
    @tokens = []
    scanner = StringScanner.new(source)
    until scanner.eos?
      next if scanner.skip(/\s+/)
      if scanner.scan(/\x27([^\x27]*)\x27/) then @tokens << [:string, scanner[1]]
      elsif scanner.scan(/\|\||&&|==|!=|[()!,]/) then @tokens << [:operator, scanner.matched]
      elsif scanner.scan(/[A-Za-z_][\w.\-*]*(?:\(\))?/) then @tokens << [:name, scanner.matched]
      else raise "unsupported expression syntax at: #{scanner.rest}"
      end
    end
  end

  def status_check?
    @tokens.any? { |kind, value| kind == :name && STATUS_FUNCTIONS.include?(value) }
  end

  def parse
    result = parse_or
    raise "unexpected trailing token: #{@tokens.first.inspect}" unless @tokens.empty?
    result
  end

  private

  def take?(operator)
    return false unless @tokens.first == [:operator, operator]
    @tokens.shift
    true
  end

  def parse_or
    left = parse_and
    while take?("||")
      right = parse_and
      left = Expression.truthy?(left) ? left : right
    end
    left
  end

  def parse_and
    left = parse_comparison
    while take?("&&")
      right = parse_comparison
      left = Expression.truthy?(left) ? right : left
    end
    left
  end

  def parse_comparison
    left = parse_unary
    loop do
      operator = ["==", "!="].find { |candidate| take?(candidate) } or break
      right = parse_unary
      unless left.class == right.class
        raise "the resolver only compares operands of one type: #{left.inspect} #{operator} #{right.inspect}"
      end
      equal = left.is_a?(String) ? left.casecmp?(right) : left == right
      left = operator == "==" ? equal : !equal
    end
    left
  end

  def parse_unary
    return !Expression.truthy?(parse_unary) if take?("!")
    parse_primary
  end

  def parse_primary
    if take?("(")
      inner = parse_or
      raise "missing closing parenthesis" unless take?(")")
      return inner
    end
    kind, value = @tokens.shift
    raise "expected an operand, got #{kind.inspect}" unless kind == :string || kind == :name
    return value if kind == :string
    if STATUS_FUNCTIONS.include?(value)
      status = @context.fetch("needs.status", "success")
      return value == "always()" || value == "#{status}()"
    end
    if %w[toJSON fromJSON].include?(value) && take?("(")
      arg = parse_or
      raise "expected closing parenthesis" unless take?(")")
      return value == "toJSON" ? arg.to_json : JSON.parse(arg)
    end
    if value == "contains" && take?("(")
      haystack = parse_or
      raise "contains() takes two arguments" unless take?(",")
      needle = parse_or
      raise "missing closing parenthesis" unless take?(")")
      return Array(haystack).any? { |item| item.to_s.casecmp?(needle.to_s) } if haystack.is_a?(Array)
      return haystack.to_s.downcase.include?(needle.to_s.downcase)
    end
    raise "unresolvable context reference: #{value}" unless @context.key?(value)
    @context.fetch(value)
  end
end
'

# Build a simulated GitHub context from KEY=VALUE overrides on top of an
# outside contributor's fork PR synchronize event: no labels, no write access,
# fork variables unset, and needed jobs successful. Short keys: event, action,
# label (the label an event adds), labels (comma-separated labels on the PR),
# association, head (head repository), number, run_id, skip_push, skip_macos,
# needs (success, failure, or cancelled: the needed jobs' results that job
# conditions and the Full suite verdict read), outcome (how every job that runs
# concludes, read only by published_checks). A push event clears the PR fields,
# which GitHub leaves empty there. Each resolver prepends this.
FULL_PLAN=$(bash "$ROOT/bin/fm-test-run.sh" --ci-plan) || fail "cannot plan full CI"
export FULL_PLAN
# shellcheck disable=SC2016  # Ruby text, not shell expansions
CONTEXT_RUBY='
require "json"
def simulated_context(workflow_name, overrides)
  o = {
    "event" => "pull_request", "action" => "synchronize", "label" => "",
    "labels" => "", "association" => "NONE", "head" => "contributor/firstmate",
    "number" => "108", "run_id" => "900001", "skip_push" => "", "skip_macos" => "",
    "needs" => "success", "outcome" => "success", "affected" => "",
    "plan" => ENV.fetch("FULL_PLAN"), "files" => nil, "serial" => nil,
    "base" => "", "sha" => "",
  }
  if overrides.any? { |pair| pair == "event=push" }
    o.merge!("action" => "", "association" => "", "head" => "", "number" => "")
  end
  overrides.each do |pair|
    key, value = pair.split("=", 2)
    raise "unknown context key #{key}" unless o.key?(key)
    o[key] = value.to_s
  end
  plan = JSON.parse(o["plan"])
  lanes = plan.fetch("lanes")
  results = %w[lint test-coverage tests-portable-parallel-1 tests-portable-parallel-2
               tests-portable-serial tests-herdr tests-hc macos-stock-bash
               tests-timing-aggregate invariants].to_h { |id| [id, {"result" => o["needs"]}] }
  %w[portable-parallel-1 portable-parallel-2 herdr hc].each do |key|
    results["tests-#{key}"]["result"] = "skipped" unless lanes.key?(key)
  end
  results["tests-portable-serial"]["result"] = o["serial"] || (plan["shards"].empty? ? "skipped" : o["needs"])
  results["macos-stock-bash"]["result"] = "skipped" if o["skip_macos"] == "1"
  {
    "github.workflow" => workflow_name,
    "vars.FM_CI_AFFECTED_TESTS" => o["affected"],
    "github.event.pull_request.base.sha" => o["base"],
    "github.event.pull_request.head.sha" => o["sha"],
    "needs.test-coverage.outputs.plan" => o["plan"],
    "needs.test-coverage.outputs.shards" => plan["shards"].to_json,
    "needs.test-coverage.outputs.parallel1" => lanes.key?("portable-parallel-1").to_s,
    "needs.test-coverage.outputs.parallel2" => lanes.key?("portable-parallel-2").to_s,
    "needs.test-coverage.outputs.herdr" => lanes.key?("herdr").to_s,
    "needs.test-coverage.outputs.hc" => lanes.key?("hc").to_s,
    "needs.tests-timing-aggregate.outputs.files" => o["files"] || plan["files"].to_s,
    "needs" => results,
    "github.repository" => "kunchenguid/firstmate",
    "github.event_name" => o["event"],
    "github.event.action" => o["action"],
    "github.event.label.name" => o["label"],
    "github.event.pull_request.labels.*.name" => o["labels"].split(","),
    "github.event.pull_request.author_association" => o["association"],
    "github.event.pull_request.head.repo.full_name" => o["head"],
    "github.event.pull_request.number" => o["number"],
    "github.run_id" => o["run_id"],
    "vars.FM_CI_SKIP_PUSH" => o["skip_push"],
    "vars.FM_CI_SKIP_MACOS" => o["skip_macos"],
    "needs.status" => o["needs"],
    "needs.*.result" => results.values.map { |job| job["result"] },
    "simulated.outcome" => o["outcome"],
  }
end

# Whether the workflow triggers start a run for this simulated event at all:
# a pull_request action outside on.pull_request.types (the GitHub default when
# absent is opened, synchronize, reopened) starts no run and publishes nothing.
# Psych reads the bare key `on` as true.
def triggered?(doc, context)
  return true unless context["github.event_name"] == "pull_request"
  triggers = doc[true] || doc["on"]
  types = triggers.fetch("pull_request", nil).to_h.fetch("types", %w[opened synchronize reopened])
  types.include?(context["github.event.action"])
end

def interpolate(raw, context)
  raw.to_s.gsub(/\$\{\{(.+?)\}\}/m) { Expression.evaluate(Regexp.last_match(1), context).to_s }
end
'

# Resolve the workflow's concurrency contract under one simulated event and
# print "<group><TAB><cancel-in-progress>".
resolve_concurrency() {  # [KEY=VALUE]...
  ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
concurrency = doc.fetch("concurrency")
context = simulated_context(doc.fetch("name"), ARGV)
puts [interpolate(concurrency.fetch("group"), context),
      interpolate(concurrency.fetch("cancel-in-progress"), context)].join("\t")
' "$CI_WORKFLOW" "$@"
}

# Print, one per line in workflow order, the jobs whose job-level `if`
# resolves true under one simulated context; an unset repository variable
# reads as the empty string, as GitHub documents.
jobs_running_under() {  # [KEY=VALUE]...
  ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
context = simulated_context(doc.fetch("name"), ARGV)
exit unless triggered?(doc, context)
doc.fetch("jobs").each do |name, job|
  puts name if Expression.condition(job["if"], context)
end
' "$CI_WORKFLOW" "$@"
}

# Run the Full suite job's steps under one simulated context exactly as the
# runner would: each step's env expressions are resolved, then its script runs
# under bash with that environment. Prints the scripts' output; the exit status
# is the job's.
run_full_suite_verdict() {  # [KEY=VALUE]...
  local script
  script=$(ruby -ryaml -rshellwords -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
context = simulated_context(doc.fetch("name"), ARGV)
doc.fetch("jobs").fetch("full-suite").fetch("steps").each do |step|
  env = step.fetch("env", {}).map { |k, v| "#{k}=#{interpolate(v, context).shellescape}" }.join(" ")
  puts "#{env} bash -c #{step.fetch("run").shellescape} || exit $?"
end
' "$CI_WORKFLOW" "$@") || fail "could not resolve the Full suite steps"
  bash -c "$script" 2>&1
}

# Print the checks one simulated run publishes, one "<name><TAB><conclusion>"
# per line: GitHub publishes a check for every job, running or skipped, so a
# skipped job still appears with conclusion skipped. Matrix jobs are expanded
# even when skipped, the stricter assumption about how GitHub names them. Job
# conditions read the needs prerequisite status as given; every running job
# concludes with the simulated outcome, and the Full suite verdict is executed
# by run_full_suite_verdict with that outcome as its needed jobs' results.
published_checks() {  # [KEY=VALUE]...
  local rows name conclusion outcome=success arg
  for arg in "$@"; do
    case $arg in outcome=*) outcome=${arg#outcome=} ;; esac
  done
  rows=$(ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
context = simulated_context(doc.fetch("name"), ARGV)
exit unless triggered?(doc, context)
doc.fetch("jobs").each do |id, job|
  runs = Expression.condition(job["if"], context)
  matrix = job.dig("strategy", "matrix") || {}
  if matrix["shard"]
    matrix["shard"] = JSON.parse(interpolate(matrix["shard"], context))
  end
  expansions = matrix.empty? ? [{}] : matrix.flat_map { |k, values| values.map { |v| { "matrix.#{k}" => v.to_s } } }
  expansions.each do |extra|
    name = interpolate(job.fetch("name", id), context.merge(extra))
    conclusion = !runs ? "skipped" : id == "full-suite" ? "verdict" : context.fetch("simulated.outcome")
    puts [name, conclusion].join("\t")
  end
end
' "$CI_WORKFLOW" "$@") || fail "could not resolve the published checks"
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r name conclusion; do
    if [ "$conclusion" = verdict ]; then
      if run_full_suite_verdict "$@" needs="$outcome" >/dev/null; then conclusion=success; else conclusion=failure; fi
    fi
    printf '%s\t%s\n' "$name" "$conclusion"
  done <<<"$rows"
}

# Print the PR's visible checks after several runs on one head, given in the
# order their checks finish: per check name, the later run's check replaces
# the earlier one, as GitHub and bin/fm-pr-merge.sh's newest-check handling
# both read it. Each argument is one run's KEY=VALUE list.
checks_after_runs() {  # <run KEY=VALUE list>...
  local run all=
  for run in "$@"; do
    # shellcheck disable=SC2086  # each argument is a deliberate word list
    all=$all$(published_checks $run)$'\n' || exit 1
  done
  printf '%s' "$all" | awk -F '\t' 'NF { latest[$1] = $2; if (!($1 in seen)) { seen[$1] = 1; names[n++] = $1 } }
    END { for (i = 0; i < n; i++) print names[i] "\t" latest[names[i]] }'
}

job_timeout() {
  ruby -ryaml -e '
puts YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" "$1"
}

# Tier membership is the executable inventory of the timeout policy: a new job
# must join a tier, and a job-level value outside these tiers is exactly the
# one-off number the policy removed.
FAST_TIER_JOBS='test-coverage invariants tests-timing-aggregate full-suite'
NORMAL_TIER_JOBS='lint tests-portable-parallel-1 tests-portable-parallel-2 macos-stock-bash'
SERIAL_TIER_JOBS='tests-portable-serial'
HEAVY_TIER_JOBS='tests-herdr tests-hc'

# Print the one timeout every listed job shares; fail on any disagreement.
tier_timeout() {  # <tier> <job>...
  local tier=$1 job first actual
  shift
  first=
  for job in "$@"; do
    actual=$(job_timeout "$job") || fail "could not read the $job timeout"
    case "$actual" in ''|*[!0-9]*) fail "$job ($tier tier) has no integer timeout, got $actual" ;; esac
    if [ -z "$first" ]; then
      first=$actual
    elif [ "$actual" != "$first" ]; then
      fail "$tier tier jobs must share one timeout, got $first and $actual ($job)"
    fi
  done
  printf '%s\n' "$first"
}

# Print every job id in the workflow, one per line.
workflow_jobs() {
  ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("jobs").keys' "$CI_WORKFLOW"
}

group_of() { printf '%s\n' "$1" | cut -f1; }
cancel_of() { printf '%s\n' "$1" | cut -f2; }

test_pr_pushes_supersede_within_one_pr() {
  local first second
  first=$(resolve_concurrency number=108 run_id=900001) || fail "could not resolve PR concurrency"
  second=$(resolve_concurrency number=108 run_id=900002) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" = "$(group_of "$second")" ] \
    || fail "two runs of one PR must share a concurrency group, got $(group_of "$first") and $(group_of "$second")"
  [ "$(cancel_of "$first")" = true ] \
    || fail "PR runs must cancel the in-progress run, got $(cancel_of "$first")"
  pass "a newer push to one PR supersedes that PR's in-flight CI"
}

test_separate_prs_do_not_cancel_each_other() {
  local one two
  one=$(resolve_concurrency number=108 run_id=900001) || fail "could not resolve PR concurrency"
  two=$(resolve_concurrency number=109 run_id=900003) || fail "could not resolve PR concurrency"
  [ "$(group_of "$one")" != "$(group_of "$two")" ] \
    || fail "distinct PRs must not share a concurrency group ($(group_of "$one"))"
  pass "distinct PRs get distinct concurrency groups"
}

# Every landed main push keeps its own CI evidence.
test_main_pushes_are_never_cancelled() {
  local first second pr
  first=$(resolve_concurrency event=push run_id=900010) || fail "could not resolve push concurrency"
  second=$(resolve_concurrency event=push run_id=900011) || fail "could not resolve push concurrency"
  pr=$(resolve_concurrency number=108 run_id=900012) || fail "could not resolve PR concurrency"
  [ "$(group_of "$first")" != "$(group_of "$second")" ] \
    || fail "each main push must get its own concurrency group, got $(group_of "$first") twice"
  [ "$(cancel_of "$first")" = false ] \
    || fail "push runs must never cancel an in-progress run, got $(cancel_of "$first")"
  [ "$(group_of "$first")" != "$(group_of "$pr")" ] \
    || fail "a PR run must never share the main push group ($(group_of "$first"))"
  pass "every main push keeps its own group and is never cancelled"
}

# DOP-167: adding any other label neither starts nor cancels a run, while the
# full-ci label joins the PR's group so it replaces the quick-check run.
test_only_the_full_ci_label_joins_the_pr_group() {
  local push other another full
  push=$(resolve_concurrency number=108 run_id=900020) || fail "could not resolve PR concurrency"
  other=$(resolve_concurrency number=108 run_id=900021 action=labeled label=bug labels=bug) \
    || fail "could not resolve unrelated label concurrency"
  another=$(resolve_concurrency number=108 run_id=900022 action=labeled label=documentation labels=bug,documentation) \
    || fail "could not resolve unrelated label concurrency"
  full=$(resolve_concurrency number=108 run_id=900023 action=labeled label=full-ci labels=full-ci) \
    || fail "could not resolve full-ci label concurrency"
  [ "$(group_of "$other")" != "$(group_of "$push")" ] && [ "$(group_of "$other")" != "$(group_of "$another")" ] \
    || fail "an unrelated label event must get its own group, got $(group_of "$other")"
  [ "$(cancel_of "$other")" = false ] \
    || fail "an unrelated label event must not cancel anything, got $(cancel_of "$other")"
  [ "$(group_of "$full")" = "$(group_of "$push")" ] && [ "$(cancel_of "$full")" = true ] \
    || fail "the full-ci label must supersede within the PR group, got $full"
  pass "only the full-ci label joins and supersedes the PR's group; other labels cancel nothing"
}

QUICK_JOBS='test-coverage invariants full-suite'

# DOP-167 direction A: an outside PR without the label runs only the quick
# checks and the Full suite verdict, which fails naming the label.
test_outside_pr_without_label_runs_only_quick_checks() {
  local action association actual out
  # The associations open fork PRs to firstmate carried on 2026-10-29.
  for association in CONTRIBUTOR FIRST_TIME_CONTRIBUTOR NONE; do
    for action in opened synchronize reopened; do
      actual=$(jobs_running_under action="$action" association="$association" | tr '\n' ' ') \
        || fail "could not resolve outside $association $action jobs"
      [ "$actual" = "$QUICK_JOBS " ] \
        || fail "an unlabelled outside PR ($association, $action) must run only $QUICK_JOBS, ran: $actual"
    done
  done
  if out=$(run_full_suite_verdict); then
    fail "the Full suite verdict must fail on an unlabelled outside PR:"$'\n'"$out"
  fi
  printf '%s\n' "$out" | grep -q 'full-ci' \
    || fail "the Full suite failure must name the full-ci label, got:"$'\n'"$out"
  pass "an unlabelled outside PR runs only the quick checks and a failing Full suite naming full-ci"
}

# DOP-167: the full-ci label and every later push run the whole suite, and the
# verdict then follows the lanes.
test_full_ci_label_runs_the_whole_suite() {
  local all actual out
  all=$(workflow_jobs | tr '\n' ' ') || fail "could not list ci.yml jobs"
  actual=$(jobs_running_under action=labeled label=full-ci labels=full-ci | tr '\n' ' ') \
    || fail "could not resolve full-ci label jobs"
  [ "$actual" = "$all" ] || fail "adding full-ci must run every job, ran: $actual"
  actual=$(jobs_running_under labels=bug,full-ci | tr '\n' ' ') || fail "could not resolve labelled push jobs"
  [ "$actual" = "$all" ] || fail "a later push to a full-ci PR must run every job, ran: $actual"
  out=$(run_full_suite_verdict labels=full-ci) \
    || fail "the Full suite verdict must pass on a labelled PR whose lanes passed:"$'\n'"$out"
  if out=$(run_full_suite_verdict labels=full-ci needs=failure); then
    fail "the Full suite verdict must fail when a lane failed:"$'\n'"$out"
  fi
  if out=$(run_full_suite_verdict labels=full-ci needs=cancelled); then
    fail "the Full suite verdict must fail when a lane was cancelled:"$'\n'"$out"
  fi
  pass "the full-ci label and later pushes run every job, and the verdict follows the lanes"
}

# DOP-167: main, own branches and write-access authors run everything as today.
test_trusted_runs_are_unchanged() {
  local all context actual out
  all=$(workflow_jobs | tr '\n' ' ') || fail "could not list ci.yml jobs"
  for context in event=push association=OWNER association=MEMBER association=COLLABORATOR head=kunchenguid/firstmate; do
    actual=$(jobs_running_under "$context" | tr '\n' ' ') || fail "could not resolve jobs for $context"
    [ "$actual" = "$all" ] || fail "$context must run every job as before, ran: $actual"
    out=$(run_full_suite_verdict "$context") \
      || fail "the Full suite verdict must pass for $context when its lanes passed:"$'\n'"$out"
  done
  pass "main pushes, own branches and write-access authors still run every job and pass the verdict"
}

# DOP-167: another label neither starts nor cancels a run: no job runs, not
# even the Full suite verdict, whose waiting failure the PR's push already
# published (Greptile review on PR #7949: a verdict from that never-cancelled
# run could otherwise finish after, and mask, a later full-ci pass).
test_unrelated_label_starts_no_job() {
  local labels association actual
  while read -r labels association; do
    actual=$(jobs_running_under action=labeled label=bug labels="$labels" association="$association") \
      || fail "could not resolve unrelated label jobs for labels=$labels association=$association"
    [ -z "$actual" ] \
      || fail "an unrelated label (labels=$labels association=$association) must run no job, ran: $(printf '%s' "$actual" | tr '\n' ' ')"
  done <<'TABLE'
bug         NONE
full-ci,bug NONE
bug         OWNER
TABLE
  pass "an unrelated label runs no job on a waiting, labelled or owner PR"
}

# Greptile review on PR #7949: an unrelated label added before full-ci starts
# a run that is never cancelled; even if its checks finish after the approved
# full-ci run, the passing Full suite must stay the visible verdict.
test_late_unrelated_label_run_never_masks_a_full_ci_pass() {
  local after
  after=$(checks_after_runs "outcome=success" \
    "action=labeled label=full-ci labels=bug,full-ci outcome=success" \
    "action=labeled label=bug labels=bug outcome=success") \
    || fail "could not merge the three runs"
  printf '%s\n' "$after" | grep -qx $'Full suite\tsuccess' \
    || fail "a late unrelated label run must leave Full suite passing, got:"$'\n'"$after"
  printf '%s\n' "$after" | grep -qx $'Lint 1\tsuccess' \
    || fail "a late unrelated label run must leave the lanes passing, got:"$'\n'"$after"
  pass "a late-finishing unrelated label run leaves a full-ci pass visible"
}

# sequence must leave the earlier failure visible under its own check names.
test_unrelated_label_never_masks_an_earlier_failure() {
  local first label expect want before after name conclusion
  while IFS='|' read -r first label expect; do
    # shellcheck disable=SC2086  # each column is a deliberate word list
    before=$(published_checks $first) || fail "could not resolve the first run for $first"
    # Every canonical check the first run published must hold the expected
    # conclusion, so the label run below has a real failure to mask.
    while IFS=$'\t' read -r name conclusion; do
      case "$expect:$name" in
        all-failed:*) want=failure ;;
        waiting:'Full suite') want=failure ;;
        waiting:'Test coverage guard'|waiting:'Repo invariants') want=success ;;
        waiting:*) want=skipped ;;
      esac
      [ "$conclusion" = "$want" ] \
        || fail "the first run ($first) must publish $name as $want before the label event, got $conclusion"
    done <<<"$before"
    after=$(checks_after_runs "$first" "$label") || fail "could not merge runs for $first"
    while IFS=$'\t' read -r name conclusion; do
      printf '%s\n' "$after" | grep -qxF "$name"$'\t'"$conclusion" \
        || fail "after an unrelated label, $name must still read $conclusion (first run: $first), got:"$'\n'"$after"
    done <<<"$before"
  done <<'TABLE'
labels=full-ci outcome=failure|action=labeled label=bug labels=full-ci,bug|all-failed
association=OWNER outcome=failure|action=labeled label=bug labels=bug association=OWNER|all-failed
outcome=success|action=labeled label=bug labels=bug|waiting
TABLE
  pass "an unrelated label after a failed or waiting suite leaves every earlier check as it was"
}

test_every_job_has_a_finite_timeout() {
  local reported
  reported=$(ruby -ryaml -e '
YAML.load_file(ARGV[0]).fetch("jobs").each do |name, job|
  timeout = job["timeout-minutes"]
  next if timeout.is_a?(Integer) && timeout > 0
  puts "#{name}: #{timeout.inspect}"
end
' "$CI_WORKFLOW") || fail "could not read job timeouts from ci.yml"
  [ -z "$reported" ] || fail "these CI jobs have no finite hang tripwire:"$'\n'"$reported"
  pass "every ci.yml job carries a finite timeout"
}

# Every job sits in exactly one tier, and the workflow carries exactly four
# distinct job-level timeouts: one per tier, no one-off numbers.
test_every_job_belongs_to_exactly_one_timeout_tier() {
  local expected actual distinct
  # shellcheck disable=SC2086
  expected=$(printf '%s\n' $FAST_TIER_JOBS $NORMAL_TIER_JOBS $SERIAL_TIER_JOBS $HEAVY_TIER_JOBS | LC_ALL=C sort)
  [ "$(printf '%s\n' "$expected" | LC_ALL=C sort -u)" = "$expected" ] \
    || fail "a job is listed in more than one timeout tier:"$'\n'"$expected"
  actual=$(workflow_jobs | LC_ALL=C sort) || fail "could not list ci.yml jobs"
  [ "$actual" = "$expected" ] \
    || fail "ci.yml jobs and the timeout tiers disagree; every job must join one tier"$'\n'"workflow: $(printf '%s' "$actual" | tr '\n' ' ')"$'\n'"tiers: $(printf '%s' "$expected" | tr '\n' ' ')"
  distinct=$(for job in $expected; do job_timeout "$job"; done | LC_ALL=C sort -u | wc -l | tr -d ' ')
  [ "$distinct" = 4 ] \
    || fail "ci.yml must carry exactly four distinct job timeouts (fast, normal, serial shard, heavy), got $distinct"
  pass "every ci.yml job belongs to one of the four timeout tiers"
}

# Fast tier: seconds-long checks share one short tripwire in the 5-10 minute band.
test_fast_tier_shares_one_short_tripwire() {
  local fast
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  [ "$fast" -ge 5 ] && [ "$fast" -le 10 ] \
    || fail "fast tier must be a 5-10 minute hang tripwire, got $fast"
  pass "fast tier jobs share one $fast minute tripwire"
}

# Normal tier: every test or lint lane shares ONE fixed 30-minute budget,
# above the fast tier. That budget is a hang tripwire, not a packing estimate.
test_normal_tier_shares_one_budget() {
  local fast normal
  # shellcheck disable=SC2086
  fast=$(tier_timeout fast $FAST_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  [ "$normal" -gt "$fast" ] \
    || fail "normal tier ($normal) must exceed the fast tier ($fast)"
  [ "$normal" = 30 ] \
    || fail "normal tier must be the single 30-minute shared budget, got $normal"
  pass "normal tier jobs share one $normal minute budget"
}

# Serial shard tier: the portable serial shards carry the indivisible
# supervision-host suite, which alone ran 29m34s of a 30-minute job, so they
# keep a 45-minute tripwire above the normal tier and below the heavy backstop.
test_serial_shard_tier_sits_between_normal_and_heavy() {
  local normal serial heavy
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  serial=$(tier_timeout serial $SERIAL_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  heavy=$(tier_timeout heavy $HEAVY_TIER_JOBS) || exit 1
  [ "$serial" -gt "$normal" ] && [ "$serial" -lt "$heavy" ] \
    || fail "serial shard tier ($serial) must sit between the normal ($normal) and heavy ($heavy) tiers"
  [ "$serial" = 45 ] \
    || fail "serial shard tier must be the single 45-minute budget, got $serial"
  pass "serial shard jobs share one $serial minute tripwire"
}

# The October 2026 serial-shard cancellations came from the two halves of this
# policy being set independently: bin/fm-test-run.sh decides how much script
# time it is willing to pack onto one shard, and this workflow decides how long
# that shard may run. A shard is only dependable when the cap it runs under
# covers the largest shard the runner will pack, with room for job overhead, so
# hold that relationship across both owners rather than two unrelated numbers.
test_serial_shard_cap_covers_the_runner_modeled_packing() {
  local serial cap_ms coverage budget_ms max_ms
  # shellcheck disable=SC2086
  serial=$(tier_timeout serial $SERIAL_TIER_JOBS) || exit 1
  cap_ms=$((serial * 60000))
  coverage=$("$ROOT/bin/fm-test-run.sh" --check-coverage 2>&1 | grep '^FM_TEST_COVERAGE ') \
    || fail "could not read serial packing figures from the runner's coverage guard"
  budget_ms=${coverage##*serial_hard_budget_ms=}
  budget_ms=${budget_ms%% *}
  max_ms=${coverage##*serial_max_ms=}
  max_ms=${max_ms%% *}
  case "$budget_ms$max_ms" in
    ''|*[!0-9]*) fail "coverage guard reported no numeric serial packing figures: $coverage" ;;
  esac
  [ "$max_ms" -le "$budget_ms" ] \
    || fail "largest modeled serial shard (${max_ms}ms) exceeds the runner's hard ceiling (${budget_ms}ms)"
  [ $((budget_ms + 600000)) -le "$cap_ms" ] \
    || fail "the serial packing ceiling (${budget_ms}ms) must leave at least ten minutes of the ${serial}-minute serial shard cap (${cap_ms}ms) for setup and runtime variance"
  pass "the ${serial} minute serial shard cap covers the runner's ${budget_ms}ms packing ceiling and its ${max_ms}ms worst modeled shard"
}

# Heavy tier: Herdr alone carries a job-level last-resort backstop above the
# normal tier, while its family-run step owns a tighter tripwire so the
# always() cleanup and timing upload still run after a hang.
test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop() {
  local normal heavy step
  # shellcheck disable=SC2086
  normal=$(tier_timeout normal $NORMAL_TIER_JOBS) || exit 1
  # shellcheck disable=SC2086
  heavy=$(tier_timeout heavy $HEAVY_TIER_JOBS) || exit 1
  [ "$heavy" -gt "$normal" ] \
    || fail "heavy tier backstop ($heavy) must exceed the normal tier ($normal)"
  [ "$heavy" -ge 60 ] && [ "$heavy" -le 75 ] \
    || fail "heavy tier backstop must stay a 60-75 minute last resort, got $heavy"
  # Each heavy lane's family-run step owns the same 20-minute tripwire shape:
  # its own timeout, an always() cleanup step that must come after it, and a
  # bound below the shared job backstop.
  while read -r lane run_step cleanup_step; do
    step=$(ruby -ryaml -e '
steps = YAML.load_file(ARGV[0]).fetch("jobs").fetch(ARGV[1]).fetch("steps")
index = steps.index { |s| s["id"] == ARGV[2] }
raise "no #{ARGV[2]} step" unless index
teardown = steps.index { |s| s["id"] == ARGV[3] }
raise "no #{ARGV[3]} step" unless teardown
raise "teardown must follow the family-run step" unless teardown > index
raise "teardown must run under always()" unless steps[teardown]["if"].to_s.strip == "always()"
puts steps[index].fetch("timeout-minutes", "none")
' "$CI_WORKFLOW" "$lane" "$run_step" "$cleanup_step") || fail "could not read the $lane family-run step"
    case "$step" in ''|*[!0-9]*) fail "the $lane family-run step needs its own timeout-minutes, got $step" ;; esac
    [ "$step" = 20 ] \
      || fail "the $lane family-run step must be the 20-minute tripwire, got $step"
    [ "$step" -lt "$heavy" ] \
      || fail "the $lane step tripwire ($step) must stay below the job backstop ($heavy)"
  done <<'LANES'
tests-herdr run-real-herdr-family cleanup-herdr-lab-sessions
tests-hc run-real-hc-family cleanup-hc-lab-sessions
LANES
  pass "each heavy lane keeps a 20 minute step tripwire under a $heavy minute job backstop"
}

# The fork opt-out is opt-in: with neither variable set every job runs on both
# events, FM_CI_SKIP_PUSH=1 empties only the push run, and FM_CI_SKIP_MACOS=1
# removes only the macOS job. A "-" in the table means the variable is unset.
test_fork_skip_variables_are_opt_in() {
  local all event skip_push skip_macos expected want actual
  all=$(workflow_jobs) || fail "could not list ci.yml jobs"
  printf '%s\n' "$all" | grep -qx macos-stock-bash \
    || fail "the macOS job is missing from ci.yml, so the table below would prove nothing"
  while read -r event skip_push skip_macos expected; do
    [ "$skip_push" != - ] || skip_push=
    [ "$skip_macos" != - ] || skip_macos=
    case $expected in
      all) want=$all ;;
      none) want= ;;
      all-but-macos) want=$(printf '%s\n' "$all" | grep -vx macos-stock-bash) ;;
      *) fail "unknown expectation $expected" ;;
    esac
    actual=$(jobs_running_under event="$event" association=OWNER skip_push="$skip_push" skip_macos="$skip_macos") \
      || fail "could not resolve the job conditions for $event FM_CI_SKIP_PUSH=$skip_push FM_CI_SKIP_MACOS=$skip_macos"
    [ "$actual" = "$want" ] \
      || fail "$event with FM_CI_SKIP_PUSH=$skip_push FM_CI_SKIP_MACOS=$skip_macos must run $expected jobs"$'\n'"ran: $(printf '%s' "$actual" | tr '\n' ' ')"$'\n'"wanted: $(printf '%s' "$want" | tr '\n' ' ')"
  done <<'TABLE'
push         - - all
pull_request - - all
push         1 - none
pull_request 1 - all
pull_request - 1 all-but-macos
push         - 1 all-but-macos
TABLE
  pass "the fork skip variables change nothing unless set, and each skips only its own run or job"
}

# Print true or false: whether one job's job-level `if` resolves true under
# one simulated context.
job_runs_under() {  # <job> [KEY=VALUE]...
  ruby -ryaml -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
job = ARGV.shift
context = simulated_context(doc.fetch("name"), ARGV)
puts Expression.condition(doc.fetch("jobs").fetch(job)["if"], context)
' "$CI_WORKFLOW" "$@"
}

# The aggregate must keep running after a failed lane so its timing summary
# still lands, while the push skip still removes it from a skipped push run.
test_timing_aggregate_still_runs_after_a_failed_lane() {
  local event skip_push expected actual
  while read -r event skip_push expected; do
    [ "$skip_push" != - ] || skip_push=
    actual=$(job_runs_under tests-timing-aggregate event="$event" association=OWNER skip_push="$skip_push" needs=failure) \
      || fail "could not resolve the aggregate condition for $event FM_CI_SKIP_PUSH=$skip_push"
    [ "$actual" = "$expected" ] \
      || fail "after a failed lane, the aggregate on $event with FM_CI_SKIP_PUSH=$skip_push must resolve $expected, got $actual"
  done <<'TABLE'
pull_request - true
push         - true
push         1 false
TABLE
  pass "the timing aggregate still runs after a failed lane unless the push run is skipped"
}

test_ci_matrices_match_executable_partitions() {
  ruby -ryaml -ropen3 -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e "$(cat <<'RUBY'
jobs = YAML.load_file(ARGV[0]).fetch("jobs")
root = ARGV[1]
serial = jobs.fetch("tests-portable-serial").fetch("strategy")
raise "serial failures must not cancel other shards" unless serial.fetch("fail-fast") == false
matrix = serial.fetch("matrix")
raise "unexpected serial dimensions" unless matrix.keys == ["shard"]
shards = JSON.parse(interpolate(matrix.fetch("shard"), simulated_context("CI", [])))
lanes, status = Open3.capture2(File.join(root, "bin/fm-test-run.sh"), "--list-lanes")
raise "cannot list runner lanes" unless status.success?
actual = lanes.lines.map(&:strip).select { |l| l.match?(/\Aportable-serial-\d+of\d+\z/) }
expected = shards.map { |s| "portable-serial-#{s}of#{shards.length}" }
raise "CI matrix and runner disagree" unless actual.sort == expected.sort
lint = jobs.fetch("lint").fetch("strategy")
raise "lint failures must not cancel another partition" unless lint.fetch("fail-fast") == false
matrix = lint.fetch("matrix")
raise "unexpected lint dimensions" unless matrix.keys == ["partition"]
parts = matrix.fetch("partition")
roots = parts.flat_map do |p|
  output, result = Open3.capture2(File.join(root, "bin/fm-lint.sh"), "--partition", "#{p}of#{parts.length}", "--list-files")
  raise "unsupported lint partition" unless result.success?
  output.lines.map(&:strip)
end
canonical, result = Open3.capture2({"CI" => "true"}, File.join(root, "bin/fm-lint.sh"), "--list-files")
raise "lint matrix loses or duplicates canonical roots" unless result.success? && roots.sort == canonical.lines.map(&:strip).sort
RUBY
)" "$CI_WORKFLOW" "$ROOT" || fail "CI partition contract"
  pass "CI matrices cover every executable serial lane and canonical lint root exactly once"
}

test_ci_keeps_the_timecap_safeguards() {
  ruby -rjson -ryaml - "$CI_WORKFLOW" <<'RUBY' || fail "CI timecap safeguards"
doc = YAML.load_file(ARGV[0])
jobs = doc.fetch("jobs")
lint = jobs.fetch("lint")
raise "lint timeout-minutes must stay 30" unless lint.fetch("timeout-minutes") == 30
raise "lint matrix must be four partitions" unless lint.fetch("strategy").fetch("matrix").fetch("partition") == [1, 2, 3, 4]
steps = lint.fetch("steps")
raise "lint must cache pinned tools" unless steps.any? { |s| s["uses"].to_s.start_with?("actions/cache@") }
cache = steps.find { |s| s["uses"].to_s.start_with?("actions/cache@") } or raise "lint cache step missing"
key = cache.dig("with", "key").to_s
installer_hash = "hashFiles('bin/fm-install-shellcheck.sh', 'bin/fm-install-actionlint.sh')"
raise "lint tool cache key must hash the installer scripts" unless key.include?(installer_hash)
raise "lint tool cache key must include runner.os and runner.arch" unless key.include?("runner.os") && key.include?("runner.arch")
raise "lint tool cache key must not hardcode checksums" if key.match?(/[0-9a-f]{64}/)
raise "lint checkout must fetch full history for --changed" unless steps.any? { |s|
  s["uses"].to_s.include?("actions/checkout@") && s.dig("with", "fetch-depth") == 0
}
lint_run = steps.find { |s| s["name"] == "Lint canonical partition" } or raise "lint step missing"
raise "PR lint must pass --changed" unless lint_run.fetch("run").include?("--changed")
raise "lint must keep FM_LINT_JOBS=1" unless lint_run.dig("env", "FM_LINT_JOBS") == "1"

serial = jobs.fetch("tests-portable-serial")
raise "serial timeout-minutes must stay 45" unless serial.fetch("timeout-minutes") == 45
raise "serial matrix must be 20 shards" unless JSON.parse(ENV.fetch("FULL_PLAN")).fetch("shards") == (1..20).to_a

%w[tests-portable-parallel-1 tests-portable-parallel-2 tests-portable-serial].each do |name|
  job = jobs.fetch(name)
  if name != "tests-portable-serial"
    raise "#{name} timeout-minutes must stay 30" unless job.fetch("timeout-minutes") == 30
  end
  job_steps = job.fetch("steps")
  tool_cache = job_steps.find { |s|
    s["uses"].to_s.start_with?("actions/cache@") && s.dig("with", "path").to_s.include?("fm-ci-tools")
  } or raise "#{name} must cache pinned tools"
  raise "#{name} tool cache key must hash the installer scripts" unless tool_cache.dig("with", "key").to_s.include?(installer_hash)
end

%w[tests-portable-parallel-1 tests-portable-parallel-2].each do |name|
  job = jobs.fetch(name)
  run = job.fetch("steps").find { |s| s["run"].to_s.include?("fm-test-run.sh --ci-lane") } or raise "#{name} run step missing"
  raise "#{name} must run with --jobs 2" unless run.fetch("run").include?("--jobs 2")
end

agg = jobs.fetch("tests-timing-aggregate")
raise "timing aggregate must depend on lint" unless Array(agg["needs"]).include?("lint")
agg_run = agg.fetch("steps").find { |s| s["run"].to_s.include?("fm-ci-budget-warn.sh") } or raise "budget warn step missing"
raise "budget warn must stay a warning, not a failing gate" if agg_run["continue-on-error"]
lint_up = lint.fetch("steps").find { |s| s["name"] == "Upload lint telemetry" } or raise "lint telemetry upload missing"
raise "lint telemetry upload must not fail the lint job when a partition has no files" unless lint_up.dig("with", "if-no-files-found") == "warn"
raise "lint telemetry download must stay a hard dependency of the aggregate" unless agg.fetch("steps").any? { |s| s["name"] == "Download lint telemetry" }

jobs.each do |name, job|
  next unless job.is_a?(Hash)
  raise "#{name} must not set continue-on-error" if job["continue-on-error"]
  Array(job["steps"]).each do |step|
    raise "#{name} step must not set continue-on-error" if step.is_a?(Hash) && step["continue-on-error"]
  end
end
RUBY
  pass "CI keeps the 15-minute packing layout, timeout tiers, lint cache, and warning-only budget check"
}

# Run a real planning or evidence step with the workflow expressions resolved.
run_ci_step() {
  local job=$1 id=$2 script
  shift 2
  script=$(ruby -ryaml -rshellwords -e "$EXPRESSION_RUBY" -e "$CONTEXT_RUBY" -e '
doc = YAML.load_file(ARGV.shift)
job, id = ARGV.shift(2)
context = simulated_context(doc.fetch("name"), ARGV)
step = doc.fetch("jobs").fetch(job).fetch("steps").find { |s| s["id"] == id }
env = step.fetch("env").map { |k, v| "#{k}=#{interpolate(v, context).shellescape}" }.join(" ")
puts "#{env} bash -c #{step.fetch("run").shellescape}"
' "$CI_WORKFLOW" "$job" "$id" "$@") || fail "could not resolve $id"
  bash -c "$script"
}

test_ci_planning() {
  local dir base head path plan out expected result tree merge behind real_git
  dir=$(fm_test_tmproot fm-ci-plan)/repo
  fm_git_identity
  fm_git_init_commit "$dir"
  mkdir -p "$dir/bin" "$dir/tests" "$dir/docs/examples" "$dir/.github/workflows" "$dir/.github/ci-npm"
  cp "$ROOT/bin/fm-test-run.sh" "$dir/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$dir/tests/"
  printf 'tests/a.test.sh\t450000\ntests/b.test.sh\t450000\ntests/c.test.sh\t1\n' > "$dir/tests/fm-test-ci-timings.tsv"
  for path in a b c unrelated fm-documentation-audiences fm-dispatch-resolve fm-arm-pretool-check; do
    printf '#!/bin/bash\nexit 0\n' > "$dir/tests/$path.test.sh"
  done
  # shellcheck disable=SC2016  # fixture text, not an expansion
  echo 'cat "$ROOT/docs/examples/crew-dispatch.json"' >> "$dir/tests/fm-dispatch-resolve.test.sh"
  echo '# fm-install-ci-npm.sh' >> "$dir/tests/unrelated.test.sh"
  git -C "$dir" add .
  git -C "$dir" commit -qm fixture
  base=$(git -C "$dir" rev-parse HEAD)
  for path in a b c; do
    echo '# changed' >> "$dir/tests/$path.test.sh"
  done
  git -C "$dir" commit -qam tests
  head=$(git -C "$dir" rev-parse HEAD)
  local -x GITHUB_OUTPUT="${dir%/*}/output" RUNNER_TEMP="${dir%/*}"
  : > "$GITHUB_OUTPUT"
  (cd "$dir" && run_ci_step test-coverage plan affected=1 base="$base" sha="$head") || fail "planning failed"
  plan=$(sed -n 's/^plan=//p' "$GITHUB_OUTPUT")
  jq -e '.mode == "affected-only" and .files == 3 and .shards == [1,2] and
    .lanes == {"portable-serial-1":["tests/a.test.sh","tests/b.test.sh"],"portable-serial-2":["tests/c.test.sh"]}' \
    <<<"$plan" >/dev/null || fail "wrong packed selection: $plan"
  assert_grep 'shards=[1,2]' "$GITHUB_OUTPUT" "matrix did not shrink"
  expected=$(published_checks association=OWNER "plan=$plan") || fail "cannot resolve selected checks"
  assert_contains "$expected" "Behavior portable serial 2" "missing selected shard"
  case "$expected" in *"Behavior portable serial 3"*) fail "empty shard scheduled" ;; esac
  out=$(run_full_suite_verdict association=OWNER "plan=$plan") || fail "affected verdict failed"
  assert_contains "$out" "affected-only, 3 distinct test files" "verdict omitted scope"
  for result in failure cancelled skipped; do
    if run_full_suite_verdict association=OWNER "plan=$plan" serial="$result" >/dev/null; then
      fail "verdict accepted $result serial lane"
    fi
  done
  if run_full_suite_verdict association=OWNER "plan=$plan" files= >/dev/null; then
    fail "verdict accepted missing evidence"
  fi
  mkdir "$RUNNER_TEMP/fm-test-aggregate"
  for path in 1 2; do
    FM_CI_PLAN="$plan" bash "$dir/bin/fm-test-run.sh" --ci-lane "portable-serial-$path" \
      --lane "portable-serial-${path}of2" --json "$RUNNER_TEMP/fm-test-aggregate/fm-test-timing-portable-serial-$path.json" \
      || fail "affected shard execution failed"
  done
  run_ci_step tests-timing-aggregate verify "plan=$plan" || fail "complete timing evidence refused"
  rm "$RUNNER_TEMP/fm-test-aggregate/fm-test-timing-portable-serial-2.json"
  if run_ci_step tests-timing-aggregate verify "plan=$plan" >/dev/null 2>&1; then
    fail "missing selected shard passed"
  fi
  for result in '' 1; do
    : > "$GITHUB_OUTPUT"
    (cd "$dir" && run_ci_step test-coverage plan event=push affected="$result" base="$base" sha="$head") || fail "push plan"
    assert_grep '"mode":"full"' "$GITHUB_OUTPUT" "push reduced"
  done
  : > "$GITHUB_OUTPUT"
  (cd "$dir" && run_ci_step test-coverage plan base="$base" sha="$head") || fail "default plan"
  assert_grep '"mode":"full"' "$GITHUB_OUTPUT" "unset switch reduced PR"
  tree=$(git -C "$dir" rev-parse 'HEAD^{tree}')
  merge=$(git -C "$dir" commit-tree "$tree" -p "$base" -p "$head" -m synthetic)
  git -C "$dir" update-ref HEAD "$merge"
  "$dir/bin/fm-test-run.sh" --ci-plan "$base" "$head" | jq -e '.mode == "affected-only"' >/dev/null || fail "synthetic merge forced full"
  "$dir/bin/fm-test-run.sh" --ci-plan "$base" "$merge" | jq -e '.mode == "full"' >/dev/null || fail "PR merge reduced"
  "$dir/bin/fm-test-run.sh" --ci-plan missing "$merge" | jq -e '.mode == "full"' >/dev/null || fail "missing base reduced"
  git -C "$dir" checkout -q --detach "$base"
  echo '# upstream' >> "$dir/bin/fm-spawn.sh"
  git -C "$dir" add .
  git -C "$dir" commit -qm upstream
  behind=$(git -C "$dir" rev-parse HEAD)
  git -C "$dir" checkout -q --detach "$base"
  echo '# main' >> "$dir/tests/lib.sh"
  git -C "$dir" add .
  git -C "$dir" commit -qm main
  git -C "$dir" merge -q --no-ff -m reconcile "$behind"
  behind=$(git -C "$dir" rev-parse HEAD)
  git -C "$dir" merge -q --no-ff -m synthetic "$head"
  for path in "$base" "$behind"; do
    plan=$("$dir/bin/fm-test-run.sh" --ci-plan "$path" "$head")
    jq -e '.mode == "affected-only" and ([.lanes[][]] | sort) == ["tests/a.test.sh","tests/b.test.sh","tests/c.test.sh"]' \
      <<<"$plan" >/dev/null || fail "PR behind main was charged for main's changes: $plan"
  done
  git -C "$dir" checkout -q --detach "$merge"
  mkdir "$RUNNER_TEMP/broken-git"
  real_git=$(command -v git)
  # shellcheck disable=SC2016  # fixture text, not an expansion
  printf '#!/bin/bash\n[ "$1" = rev-list ] || exec "%s" "$@"\n' "$real_git" > "$RUNNER_TEMP/broken-git/git"
  chmod +x "$RUNNER_TEMP/broken-git/git"
  PATH="$RUNNER_TEMP/broken-git:$PATH" "$dir/bin/fm-test-run.sh" --ci-plan "$base" "$head" \
    | jq -e '.mode == "full"' >/dev/null || fail "unexpected planner error did not run everything"
  for path in .github/workflows/ci.yml .github/ci-npm/package.json .github/ci-npm/package-lock.json \
    bin/fm-install-ci-npm.sh bin/fm-install-shellcheck.sh bin/fm-install-actionlint.sh bin/fm-install-herdr.sh \
    bin/fm-install-treehouse.sh bin/fm-install-hc.sh bin/fm-lint.sh bin/fm-lint-workflows.sh \
    bin/fm-herdr-ci-cleanup.sh bin/fm-hc-ci-cleanup.sh bin/fm-test-run.sh bin/fm-test-isolation-proof.sh bin/fm-timeout-lib.sh \
    tests/fm-test-ci-timings.tsv tests/lib.sh tests/fixtures.sh tests/git-config-helpers.sh tests/unmapped.txt; do
    echo '# changed' >> "$dir/$path"
    git -C "$dir" add "$path"
    git -C "$dir" commit -qm "$path"
    "$dir/bin/fm-test-run.sh" --ci-plan "$(git -C "$dir" rev-parse HEAD^)" "$(git -C "$dir" rev-parse HEAD)" \
      | jq -e '.mode == "full"' >/dev/null || fail "$path reduced"
  done
  while IFS='|' read -r path expected; do
    echo '# changed' >> "$dir/$path"
    git -C "$dir" add "$path"
    git -C "$dir" commit -qm "$path"
    plan=$("$dir/bin/fm-test-run.sh" --ci-plan "$(git -C "$dir" rev-parse HEAD^)" "$(git -C "$dir" rev-parse HEAD)")
    jq -e --argjson expected "$expected" '.mode == "affected-only" and ([.lanes[][]] | sort) == $expected' \
      <<<"$plan" >/dev/null || fail "$path plan: $plan"
    run_full_suite_verdict association=OWNER "plan=$plan" >/dev/null || fail "$path verdict"
  done <<'EOF'
docs/guide.md|["tests/fm-documentation-audiences.test.sh"]
README.md|["tests/fm-documentation-audiences.test.sh"]
tests/fm-arm-pretool-check.test.sh|["tests/fm-arm-pretool-check.test.sh"]
docs/examples/crew-dispatch.json|["tests/fm-dispatch-resolve.test.sh","tests/fm-documentation-audiences.test.sh"]
EOF
  echo '# changed' >> "$dir/LICENSE"
  git -C "$dir" add LICENSE
  git -C "$dir" commit -qm license
  "$dir/bin/fm-test-run.sh" --ci-plan "$(git -C "$dir" rev-parse HEAD^)" "$(git -C "$dir" rev-parse HEAD)" \
    | jq -e '.mode == "full"' >/dev/null || fail "empty selection reduced"
  git -C "$dir" rm -q docs/guide.md
  echo '# changed' >> "$dir/tests/a.test.sh"
  git -C "$dir" commit -qam removal
  "$dir/bin/fm-test-run.sh" --ci-plan "$(git -C "$dir" rev-parse HEAD^)" "$(git -C "$dir" rev-parse HEAD)" \
    | jq -e '.mode == "full"' >/dev/null || fail "removed path reduced"
  pass "CI packs affected tests, verifies each shard and falls back on uncertain selections"
}

test_ci_nightly() {
  local all
  all=$(workflow_jobs)
  [ -z "$(jobs_running_under event=schedule)" ] || fail "nightly enabled by default"
  [ "$(jobs_running_under event=schedule affected=1 skip_push=1)" = "$all" ] || fail "nightly suppressed"
  [ "$(jobs_running_under event=workflow_dispatch skip_push=1)" = "$all" ] || fail "manual run suppressed"
  pass "nightly opt-in and manual full runs ignore the push skip"
}

test_macos_shared_check() {
  local dir head url script real_git clone
  dir=$(fm_test_tmproot fm-macos-check)
  fm_git_identity
  url=https://github.com/example/repo/pull/123
  real_git=$(command -v git)
  mkdir -p "$dir/home/state" "$dir/fakebin"
  fm_git_init_commit "$dir/source"
  mkdir -p "$dir/source/bin"
  cat > "$dir/source/bin/fm-macos-stock-bash.sh" <<'PROBE'
#!/bin/bash
set -eu
echo "shared probe $BASH"
if [ "$RUNNER_TEMP" = "$TMPDIR" ]; then
  [ -z "${FM_HOME:-}${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]
  [ "$HOME" != "$TMPDIR" ] && [ "$npm_config_prefix" = "$HOME/npm" ]
  [ ! -e "$HOME/.npmrc" ]
  echo "clean probe $(git rev-parse HEAD) $PWD"
fi
PROBE
  git -C "$dir/source" add bin
  git -C "$dir/source" commit -qm probe
  head=$(git -C "$dir/source" rev-parse HEAD)
  script=$(ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("jobs").fetch("macos-stock-bash").fetch("steps").last.fetch("run")' "$CI_WORKFLOW")
  (cd "$dir/source" && RUNNER_TEMP="$dir" TMPDIR="$dir/tmp" /bin/bash -c "$script") > "$dir/ci" 2>&1 \
    || fail "CI probe failed: $(cat "$dir/ci")"
  assert_grep 'shared probe /bin/bash' "$dir/ci" "CI skipped the shared script"

  cat > "$dir/fakebin/gh-axi" <<'FAKE'
#!/bin/bash
set -eu
[ "$1 $2" = 'api /repos/example/repo/pulls/123' ]
jq -r "${!#} | \"head: \\(.head)\"" "$FIXTURE/pr.json"
FAKE
  cat > "$dir/fakebin/git" <<FAKE
#!/bin/bash
set -eu
if [ "\$1" = fetch ]; then
  echo fetched >> "$dir/fetches"
  if [ -e "$dir/moved" ]; then
    exec "$real_git" fetch --depth=1 "$dir/source" HEAD
  fi
  exec "$real_git" fetch --depth=1 "$dir/source" "\${!#}"
fi
exec "$real_git" "\$@"
FAKE
  chmod +x "$dir/fakebin/"*
  printf '{"head":{"repo":{"id":2},"sha":"%s"},"base":{"repo":{"id":1}}}\n' "$head" > "$dir/pr.json"
  local -x FIXTURE="$dir" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state"
  local -x PATH="$dir/fakebin:$PATH" GH_TOKEN=fake GITHUB_TOKEN=fake
  if "$ROOT/bin/fm-pr-macos.sh" "$url" > "$dir/fork" 2>&1; then fail "fork accepted"; fi
  assert_grep fork "$dir/fork" "fork refusal missing"
  [ ! -e "$dir/fetches" ] || fail "fork fetched"
  sed 's/"id":2/"id":1/' "$dir/pr.json" > "$dir/same"
  mv "$dir/same" "$dir/pr.json"
  "$ROOT/bin/fm-pr-macos.sh" "$url" > "$dir/local" 2>&1 || fail "local probe failed: $(cat "$dir/local")"
  assert_grep 'shared probe /bin/bash' "$dir/local" "local run skipped the shared script"
  assert_grep "clean probe $head " "$dir/local" "local run inherited credentials or checked the wrong head"
  [ ! -e "$(awk '/^clean probe / {print $4}' "$dir/local")" ] || fail "clone survived"
  assert_grep "passed github.com/example/repo $head" "$dir/home/state/pr-macos/github.com/example/repo/$head" "local evidence missing"
  git -C "$dir/source" commit --allow-empty -qm moved
  : > "$dir/moved"
  if "$ROOT/bin/fm-pr-macos.sh" "$url" > "$dir/mismatch" 2>&1; then fail "wrong head accepted"; fi
  assert_no_grep 'shared probe' "$dir/mismatch" "wrong head executed"
  assert_grep "failed github.com/example/repo $head" "$dir/home/state/pr-macos/github.com/example/repo/$head" "failed rerun left a pass"
  pass "CI and the local command run the shared stock Bash entrypoint and forks are refused"

  local signal record child runner rc
  rm "$dir/moved"
  cat > "$dir/source/bin/fm-macos-stock-bash.sh" <<PROBE
#!/bin/bash
[ -e "$dir/hang" ] || exit 0
trap 'sleep 1; [ -e bin/fm-macos-stock-bash.sh ] && [ -e "$dir/lock-path/pid" ] && : > "$dir/stopped"; exit 0' TERM INT HUP
sleep 300 &
echo "\$! \$PWD" > "$dir/job.new"
mv "$dir/job.new" "$dir/job"
wait
PROBE
  git -C "$dir/source" commit -qam hang
  head=$(git -C "$dir/source" rev-parse HEAD)
  printf '{"head":{"repo":{"id":1},"sha":"%s"},"base":{"repo":{"id":1}}}\n' "$head" > "$dir/pr.json"
  record="$dir/home/state/pr-macos/github.com/example/repo/$head"
  ln -s "$record.running" "$dir/lock-path"
  for signal in HUP INT TERM KILL; do
    rm -f "$dir/job" "$dir/stopped"
    : > "$dir/hang"
    # Perl expands its own arguments.
    # shellcheck disable=SC2016
    perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$ROOT/bin/fm-pr-macos.sh" "$url" > "$dir/interrupted" 2>&1 &
    runner=$!
    for _ in $(seq 200); do [ ! -e "$dir/job" ] || break; sleep 0.1; done
    [ -e "$dir/job" ] || fail "$signal: job did not start: $(cat "$dir/interrupted")"
    read -r child clone < "$dir/job"
    if "$ROOT/bin/fm-pr-macos.sh" "$url" > "$dir/concurrent" 2>&1; then fail "$signal: concurrent run accepted"; fi
    assert_grep 'already running' "$dir/concurrent" "$signal: live lock not honored"
    kill -"$signal" "$runner"
    rc=0
    wait "$runner" 2>/dev/null || rc=$?
    [ "$rc" -ne 0 ] || fail "$signal: interrupted check succeeded"
    if [ "$signal" = KILL ]; then
      assert_present "$record.running" "KILL: expected a leftover lock"
      for _ in $(seq 100); do kill -0 "$child" 2>/dev/null || break; sleep 0.1; done
      rm -rf "${clone%/clone}"
    else
      assert_present "$dir/stopped" "$signal: clone or lock went away before the job stopped"
      assert_absent "$clone" "$signal: clone survived"
      assert_absent "$record.running" "$signal: lock survived"
    fi
    ! kill -0 "$child" 2>/dev/null || fail "$signal: job outlived the check"
    assert_grep "running github.com/example/repo $head" "$record" "$signal: interrupted check changed its result"
    rm "$dir/hang"
    "$ROOT/bin/fm-pr-macos.sh" "$url" > "$dir/rerun" 2>&1 || fail "$signal: rerun blocked: $(cat "$dir/rerun")"
    assert_grep "passed github.com/example/repo $head" "$record" "$signal: rerun did not record a pass"
    assert_absent "$record.running" "$signal: rerun left its lock"
  done
  pass "an interrupted local check stops its job first and never blocks a rerun"
}

test_ci_planning
test_ci_nightly
test_macos_shared_check
test_ci_matrices_match_executable_partitions
test_ci_keeps_the_timecap_safeguards
test_pr_pushes_supersede_within_one_pr
test_separate_prs_do_not_cancel_each_other
test_main_pushes_are_never_cancelled
test_only_the_full_ci_label_joins_the_pr_group
test_outside_pr_without_label_runs_only_quick_checks
test_full_ci_label_runs_the_whole_suite
test_trusted_runs_are_unchanged
test_unrelated_label_starts_no_job
test_late_unrelated_label_run_never_masks_a_full_ci_pass
test_unrelated_label_never_masks_an_earlier_failure
test_fork_skip_variables_are_opt_in
test_timing_aggregate_still_runs_after_a_failed_lane
test_every_job_has_a_finite_timeout
test_every_job_belongs_to_exactly_one_timeout_tier
test_fast_tier_shares_one_short_tripwire
test_normal_tier_shares_one_budget
test_serial_shard_tier_sits_between_normal_and_heavy
test_serial_shard_cap_covers_the_runner_modeled_packing
test_heavy_tier_keeps_a_step_tripwire_under_a_job_backstop
