# The decision board: asks Jev, OpenAI Decisions and Gemini Decision 2 whether a pull request needs a human
# review, based on its description and changed files, and combines their answers into one verdict.
# Each member gets one request that also asks the question for every changed file, so file verdicts cost a
# few tokens and no extra requests. The members are asked at the same time; a member that fails is left out.
# A small language model (writer) then explains how the board reached its verdict, without describing the PR.
#
#   PrReviewDecider.new(github: Github::Client.new(token), jev: Jev::Client.new, **PrReviewDecider.board).decide("owner/repo", 42)
class PrReviewDecider
  QUESTION_ID = "needs_human_review"
  FILE_QUESTION_PREFIX = "file_"
  CHOICES = {
    "yes" => "Risky or complex changes (security, auth, payments, data migrations, architecture, core business logic, " \
             "concurrency) where mistakes are costly. A human must review.",
    "llm_enough" => "Non-trivial but low-risk changes (small features, refactors, tests, contained bug fixes) where an " \
                    "automated LLM review is sufficient.",
    "no" => "Trivial and safe changes (typos, docs, formatting, comments, version bumps, generated files) that need no review."
  }.freeze
  MAX_DIFF_BYTES = 100_000
  # Each file question repeats the criteria (about 100 tokens), so this keeps them well inside Jev's 64k context.
  MAX_FILE_QUESTIONS = 100

  # The pull request is too big for Jev to read, even with the diff cut to MAX_DIFF_BYTES.
  class TooLarge < Jev::Client::Error
    attr_reader :pull_request

    def initialize(pull_request)
      @pull_request = pull_request
      super("#{pull_request.number ? "##{pull_request.number}" : "This diff"} is too big for Jev to read in one go.")
    end
  end

  # Board members' names, in the order they're shown. Jev is always on the board.
  MEMBERS = %w[jev openai gemini].freeze
  MEMBER_NAMES = { "jev" => "Jev", "openai" => "OpenAI", "gemini" => "Gemini" }.freeze
  # The API each member answers through, shown on the verdict page next to its model.
  MEMBER_APIS = { "jev" => "System One API", "openai" => "Decisions API", "gemini" => "Decisions API" }.freeze
  MEMBER_ERRORS = [ Jev::Client::Error, Openai::DecisionsClient::Error, Gemini::DecisionsClient::Error ].freeze

  # model is the member's model for a member's decision, nil for the board's.
  Decision = Data.define(:choice, :probabilities, :confidence, :model)
  # A file's verdict, or why there is none (skipped: :no_patch, :too_large, :too_many or :no_answer).
  # votes: each answering member's choice for the file.
  FileVerdict = Data.define(:file, :decision, :skipped, :votes)
  # votes: member name => Decision, or the error message of a member that failed.
  # usage: Jev's token counts, which the allowance accounts for.
  Result = Data.define(:pull_request, :files, :decision, :votes, :summary, :diff_truncated, :usage)

  # The members other than Jev and the summary writer, for the API keys that are set.
  def self.board
    { others: { "openai" => AppSecrets[:openai_api_key] && Openai::DecisionsClient.new,
                "gemini" => AppSecrets[:gemini_api_key] && Gemini::DecisionsClient.new }.compact,
      writer: AppSecrets[:anthropic_api_key] && Anthropic::Client.new }
  end

  # others: member name => client with Jev::Client's ask interface. writer: an Anthropic::Client, or nil for no summary.
  def initialize(github:, jev:, others: {}, writer: nil)
    @github = github
    @members = { "jev" => jev }.merge(others)
    @writer = writer
  end

  def decide(full_name, number, pull_request: nil, files: nil)
    pull_request ||= @github.pull_request(full_name, number)
    files ||= @github.pull_request_files(full_name, number)
    patches = patches_within_budget(files)
    asked = files.each_index.select { |i| patches[i] }.first(MAX_FILE_QUESTIONS)

    responses, errors = ask_members(state_for(full_name, pull_request, files, patches), questions_for(asked))
    # Jev has the smallest context window, so its answer decides what counts as too big.
    raise TooLarge, pull_request if errors["jev"].is_a?(Jev::Client::TooLarge)
    yield responses["jev"]&.usage.to_h if block_given?

    votes = member_decisions(responses, QUESTION_ID)
    raise(errors["jev"] || Jev::Client::Error.new("No board member answered the review question.")) if votes.empty?

    decision = combine(votes.values)
    verdicts = files.each_with_index.map do |file, i|
      file_votes = asked.include?(i) ? member_decisions(responses, "#{FILE_QUESTION_PREFIX}#{i}") : {}
      skipped = if file_votes.any? then nil
      elsif file.patch.blank? then :no_patch
      elsif patches[i].nil? then :too_large
      elsif asked.include?(i) then :no_answer
      else :too_many
      end
      FileVerdict.new(file: file, decision: (combine(file_votes.values) if file_votes.any?), skipped: skipped,
                      votes: file_votes.transform_values(&:choice))
    end

    all_votes = MEMBERS.filter_map do |name|
      next unless @members.key?(name)

      [ name, votes[name] || errors[name]&.message || "No answer." ]
    end.to_h
    Result.new(pull_request: pull_request, files: verdicts, decision: decision, votes: all_votes,
               summary: summarize(decision, all_votes, verdicts),
               diff_truncated: patches.compact.size < files.count { |f| f.patch.present? }, usage: responses["jev"]&.usage.to_h)
  end

  # Averages the members' probabilities and picks the most likely option, but never "no review" when any
  # member thinks a human review is more likely than not.
  def combine(decisions)
    average = CHOICES.keys.to_h { |key| [ key, (decisions.sum { |d| d.probabilities[key].to_f } / decisions.size).round(4) ] }
    choice = average.max_by { |_key, probability| probability }.first
    choice = "llm_enough" if choice == "no" && decisions.any? { |d| d.probabilities["yes"].to_f > 0.5 }
    Decision.new(choice: choice, probabilities: average, confidence: average[choice], model: nil)
  end

  private
    # Every member at once. Returns [responses, errors], each keyed by member name.
    def ask_members(state, questions)
      outcomes = @members.to_h do |name, client|
        [ name, Thread.new do
          client.ask(state: state, questions: questions)
        rescue *MEMBER_ERRORS => error
          error
        end ]
      end.transform_values(&:value)
      outcomes.partition { |_name, outcome| outcome.is_a?(Exception) }.map(&:to_h).reverse
    end

    # Each member's valid decision on one question. A missing or odd answer leaves that member out of it.
    def member_decisions(responses, question_id)
      responses.filter_map do |name, response|
        [ name, decision_from(response, question_id) ]
      rescue Jev::Client::Error
        nil
      end.to_h
    end

    # Up to two sentences on how the board reached its verdict: the split, the margin, the safety rule, missing
    # members and files the members disagreed on. The writer gets votes, facts worked out here and the names of
    # split files, but no title, description or code, so it can't describe the PR. Optional: no writer, or a
    # failed call, leaves the verdict without one.
    def summarize(decision, votes, verdicts)
      return unless @writer

      facts = decision_facts(decision, votes, verdicts)
      text = @writer.write(<<~PROMPT)
        You explain how a pull request triage board reached its verdict. Don't describe the pull request or its
        code: readers already know it. Each judge estimated how likely each option is; the verdict is the option
        with the highest average, except that it is never "No review" when any judge rates "Human review" above
        50% (the safety rule). Using only the facts below, write at most two short sentences, at most 40 words in
        total, plain and friendly, no markdown, on how the votes produced the verdict. Pick what's most useful: a
        unanimous or split vote and who dissented, a close lead, the safety rule raising the result, a majority
        that the average overruled, a judge that didn't answer, files where the judges disagreed and how each was
        settled. Mention only facts given below; anything missing below didn't happen, so mention the safety rule
        only when safety_rule_raised_it_from is given. files_where_judges_split has each judge's vote on that one
        file, which can differ from its vote on the whole pull request: say "on <file>" and don't set file votes
        against whole-PR votes. Quote at most two
        percentages in total. Use the judge and option names exactly as given. For example: "Unanimous
        for Human review, with OpenAI the most certain at 94%. They split only on the test file, where Jev and
        Gemini's LLM review outvoted OpenAI."

        #{facts.to_json}
      PROMPT
      tidy_summary(text, rule_changed: facts.key?(:safety_rule_raised_it_from))
    rescue Anthropic::Client::Error
      nil
    end

    MAX_SPLIT_FILES = 10
    RULE_MENTION = /safety rule|above 50%/i

    # Keeps the first two sentences, since Haiku sometimes adds a third restating the rule. Unless the rule changed
    # the verdict, drops what Haiku says about it anyway ("..., so the safety rule didn't apply"): first the clause,
    # then any sentence still about it.
    def tidy_summary(text, rule_changed:)
      sentences = text.split(/(?<=[.!?])\s+/)
      unless rule_changed
        sentences = sentences.map { |s| s.sub(/,?\s+(?:and|so|but|while|since)\s[^.!?,]*(?:#{RULE_MENTION.source})[^.!?]*(?=[.!?]\z)/i, "") }
                             .grep_v(RULE_MENTION)
      end
      sentences.first(2).join(" ").presence
    end

    # What the writer may mention. Facts about things that didn't happen (no rule, no split, everyone answered)
    # are left out, because the writer otherwise reports them as news.
    def decision_facts(decision, votes, verdicts)
      answered = votes.select { |_name, vote| vote.is_a?(Decision) }
      ranked = decision.probabilities.sort_by { |_key, probability| -probability }
      rule_changed = ranked.first.first != decision.choice
      runner_up = ranked.find { |key, _probability| key != decision.choice }
      certainty = answered.to_h { |name, vote| [ MEMBER_NAMES.fetch(name), percent(vote.probabilities[vote.choice]) ] }
      majority, backers = answered.group_by { |_name, vote| vote.choice }.max_by { |_choice, group| group.size }
      split_files = verdicts.select { |verdict| verdict.decision && verdict.votes.values.uniq.size > 1 }
      missing = votes.keys.reject { |name| answered.key?(name) }

      {
        verdict: label(decision.choice),
        average: labelled(decision.probabilities),
        votes: answered.to_h { |name, vote| [ MEMBER_NAMES.fetch(name), { vote: label(vote.choice), probabilities: labelled(vote.probabilities) } ] },
        agreeing_with_verdict: "#{answered.count { |_name, vote| vote.choice == decision.choice }} of #{answered.size}",
        most_certain: only_one(certainty, certainty.values.max),
        least_certain: only_one(certainty, certainty.values.min),
        # The rule's margin would be negative, so it's only given when the top average won.
        average_lead_over_runner_up: ({ option: label(runner_up.first), points: percent(decision.probabilities[decision.choice] - runner_up.last) } unless rule_changed),
        safety_rule_raised_it_from: (label(ranked.first.first) if rule_changed),
        majority_voted_otherwise: (if backers.size * 2 > answered.size && majority != decision.choice
          { option: label(majority), judges: backers.map { |name, _vote| MEMBER_NAMES.fetch(name) },
            why: "the average, which weighs how sure each judge is, favored #{label(decision.choice)}" }
                                   end),
        did_not_answer: (missing.map { |name| MEMBER_NAMES.fetch(name) } if missing.any?),
        files_where_judges_split: (split_files.first(MAX_SPLIT_FILES).map do |verdict|
          { file: verdict.file.filename, votes_on_this_file: verdict.votes.to_h { |name, choice| [ MEMBER_NAMES.fetch(name), label(choice) ] },
            file_verdict: label(verdict.decision.choice) }
        end if split_files.any?)
      }.compact
    end

    # The judge with this certainty, unless there's a tie or only one judge, which the writer would trip over.
    def only_one(certainty, value)
      names = certainty.select { |_name, percent| percent == value }.keys
      names.first if names.one? && certainty.size > 1
    end

    def percent(probability) = (probability.to_f * 100).round

    def label(choice) = PrAssessment::VERDICTS.fetch(choice)[:label]

    def labelled(probabilities)
      CHOICES.keys.to_h { |key| [ label(key), "#{percent(probabilities[key])}%" ] }
    end

    def questions_for(file_indexes)
      file_questions = file_indexes.to_h do |i|
        [ "#{FILE_QUESTION_PREFIX}#{i}", question("Does the change to `files[#{i}]` need a review from a human?") ]
      end
      { QUESTION_ID => question("Does this PR need a review from a human?") }.merge(file_questions)
    end

    def question(instructions)
      { type: "choice", instructions: instructions, criteria: CHOICES }
    end

    # Whole patches, in GitHub's order, until MAX_DIFF_BYTES is spent. A patch that doesn't fit is
    # left out rather than cut, so every file Jev answers for is one it read in full.
    def patches_within_budget(files)
      budget = MAX_DIFF_BYTES
      files.map do |file|
        next if file.patch.blank? || file.patch.bytesize > budget

        budget -= file.patch.bytesize
        file.patch
      end
    end

    def state_for(full_name, pull_request, files, patches)
      {
        repository: full_name,
        title: pull_request.title,
        description: pull_request.body.to_s.truncate(5_000),
        author: pull_request.author_login,
        base_branch: pull_request.base_ref,
        head_branch: pull_request.head_ref,
        stats: { additions: pull_request.additions, deletions: pull_request.deletions, changed_files: pull_request.changed_files },
        files: files.zip(patches).map do |file, patch|
          entry = { filename: file.filename, previous_filename: file.previous_filename, status: file.status,
                    additions: file.additions, deletions: file.deletions }.compact
          entry.merge(patch ? { patch: patch } : { patch_omitted: file.patch.present? ? "left out to fit the size limit" : "binary or no text diff" })
        end
      }
    end

    def decision_from(response, question_id)
      answer = response.answers&.dig(question_id)
      raise Jev::Client::Error, "#{response.model} didn't answer the review question." unless answer

      choice = answer["choice"]
      raise Jev::Client::Error, "#{response.model} answered with an unknown option: #{choice.inspect}." unless CHOICES.key?(choice)

      Decision.new(choice: choice, probabilities: answer["probabilities"].to_h, confidence: answer["confidence"], model: response.model)
    end
end
