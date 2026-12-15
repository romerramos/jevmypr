# The decision board: asks Jev, OpenAI Decisions and Gemini Decision 1 whether a pull request needs a human
# review, based on its description and changed files, and combines their answers into one verdict.
# Each member gets one request that also asks the question for every changed file, so file verdicts cost a
# few tokens and no extra requests. The members are asked at the same time; a member that fails is left out.
# A small language model (writer) then explains the votes in two sentences.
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
               summary: summarize(pull_request, decision, all_votes),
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

    # Two sentences on what the PR changes, how the members voted and why. Optional: no writer, or a failed
    # call, leaves the verdict without one.
    def summarize(pull_request, decision, votes)
      return unless @writer

      board = {
        pull_request: { title: pull_request.title, additions: pull_request.additions, deletions: pull_request.deletions,
                        changed_files: pull_request.changed_files },
        votes: votes.to_h do |name, vote|
          [ MEMBER_NAMES.fetch(name), vote.is_a?(Decision) ? { vote: label(vote.choice), probabilities: labelled(vote.probabilities) } : "did not answer" ]
        end,
        final: { verdict: label(decision.choice), average_probabilities: labelled(decision.probabilities) }
      }
      @writer.write(<<~PROMPT)
        You explain a pull request triage verdict to developers. Three judges each estimated how likely each option
        is; the final verdict is the option with the highest average, except that it is never "No review" when any
        judge rates "Human review" above 50%. Write exactly two sentences, plain and friendly, no markdown. The first,
        at most 15 words, says what the pull request changes. The second, at most 25 words, says how the judges
        voted and why the final verdict follows; name the judges. Quote at most one percentage, and don't list line
        or file counts, and don't restate the voting rule. Use the option names exactly as given. Don't invent details
        that aren't in the data. Aim for this length and tone: "This adds retries to the Stripe webhook job. Jev and
        OpenAI chose Human review and Gemini LLM review, so a teammate should take a look."

        #{board.to_json}
      PROMPT
        .split(/(?<=[.!?])\s+/).first(2).join(" ") # Haiku sometimes adds a third sentence restating the rule.
    rescue Anthropic::Client::Error
      nil
    end

    def label(choice) = PrAssessment::VERDICTS.fetch(choice)[:label]

    def labelled(probabilities)
      CHOICES.keys.to_h { |key| [ label(key), "#{(probabilities[key].to_f * 100).round}%" ] }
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
