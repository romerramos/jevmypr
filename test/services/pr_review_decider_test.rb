require "test_helper"

class PrReviewDeciderTest < ActiveSupport::TestCase
  class FakeGithub
    attr_reader :files

    def initialize(files: [ self.class.file("README.md", "+typo fix") ])
      @files = files
    end

    def self.file(filename, patch, status: "modified")
      Github::Client::FileChange.new(filename: filename, previous_filename: nil, status: status, additions: 1, deletions: 1, patch: patch)
    end

    def pull_request(full_name, number)
      Github::Client::PullRequest.new(number: number, title: "Fix README typo", body: "Small fix", html_url: "https://github.com/#{full_name}/pull/#{number}",
                                      draft: false, author_login: "ana", author_avatar_url: nil, base_ref: "main", head_ref: "typo", head_sha: "abc123",
                                      additions: 1, deletions: 1, changed_files: 1, updated_at: Time.current)
    end

    def pull_request_files(*) = files
  end

  class FakeJev
    attr_reader :calls

    # Answers every question with `answer`, unless `answers` names one by id (nil leaves it unanswered).
    def initialize(answer, answers: {})
      @answer = answer
      @answers = answers
      @calls = []
    end

    def ask(**kwargs)
      @calls << kwargs
      answers = kwargs[:questions].keys.to_h { |id| [ id, @answers.fetch(id, @answer) ] }.compact
      Jev::Client::Response.new(model: "jev-1.13.0", answers: answers, usage: {})
    end
  end

  test "asks Jev the review question with the PR as state and returns its decision" do
    jev = FakeJev.new({ "type" => "choice", "choice" => "no", "probabilities" => { "yes" => 0.05, "llm_enough" => 0.15, "no" => 0.8 }, "confidence" => 0.74 })

    result = PrReviewDecider.new(github: FakeGithub.new, jev: jev).decide("acme/web", 7)

    assert_equal "no", result.decision.choice
    assert_equal 0.8, result.decision.probabilities["no"]
    assert_equal 0.8, result.decision.confidence
    assert_equal "jev-1.13.0", result.votes["jev"].model
    assert_equal "Fix README typo", result.pull_request.title
    assert_not result.diff_truncated

    call = jev.calls.sole
    question = call[:questions][PrReviewDecider::QUESTION_ID]
    assert_equal "choice", question[:type]
    assert_equal "Does this PR need a review from a human?", question[:instructions]
    assert_equal %w[yes llm_enough no], question[:criteria].keys
    assert_equal "acme/web", call[:state][:repository]
    assert_equal({ filename: "README.md", status: "modified", additions: 1, deletions: 1, patch: "+typo fix" }, call[:state][:files].sole)
  end

  test "asks about every file in the same request, pointing each question at its file" do
    files = [ FakeGithub.file("app/auth.rb", "+token check"), FakeGithub.file("logo.png", nil), FakeGithub.file("README.md", "+typo") ]
    jev = FakeJev.new({ "choice" => "llm_enough", "probabilities" => { "llm_enough" => 0.6 }, "confidence" => 0.6 },
                      answers: { "file_0" => { "choice" => "yes", "probabilities" => { "yes" => 0.9 }, "confidence" => 0.8 } })

    result = PrReviewDecider.new(github: FakeGithub.new(files: files), jev: jev).decide("acme/web", 7)

    call = jev.calls.sole
    assert_equal [ PrReviewDecider::QUESTION_ID, "file_0", "file_2" ], call[:questions].keys
    assert_equal "Does the change to `files[2]` need a review from a human?", call[:questions]["file_2"][:instructions]
    assert_equal call[:questions][PrReviewDecider::QUESTION_ID][:criteria], call[:questions]["file_2"][:criteria]
    assert_equal "binary or no text diff", call[:state][:files][1][:patch_omitted]

    assert_equal [ "yes", nil, "llm_enough" ], result.files.map { |f| f.decision&.choice }
    assert_equal [ nil, :no_patch, nil ], result.files.map(&:skipped)
    assert_equal 0.9, result.files.first.decision.probabilities["yes"]
  end

  test "a missing file answer leaves only that file without a verdict" do
    files = [ FakeGithub.file("a.rb", "+a"), FakeGithub.file("b.rb", "+b") ]
    jev = FakeJev.new({ "choice" => "no", "probabilities" => { "no" => 0.6 }, "confidence" => 0.6 }, answers: { "file_1" => { "choice" => "maybe" } })

    result = PrReviewDecider.new(github: FakeGithub.new(files: files), jev: jev).decide("acme/web", 7)

    assert_equal "no", result.decision.choice
    assert_equal [ nil, :no_answer ], result.files.map(&:skipped)
  end

  test "leaves out whole patches past the size budget instead of cutting them" do
    half = PrReviewDecider::MAX_DIFF_BYTES / 2
    files = [ FakeGithub.file("a.rb", "+" * half), FakeGithub.file("big.rb", "+" * (half + 1)), FakeGithub.file("c.rb", "+small") ]
    jev = FakeJev.new({ "choice" => "yes", "probabilities" => {}, "confidence" => 0.5 })

    result = PrReviewDecider.new(github: FakeGithub.new(files: files), jev: jev).decide("acme/web", 7)

    assert result.diff_truncated
    state_files = jev.calls.sole[:state][:files]
    assert_equal [ half, nil, 6 ], state_files.map { |f| f[:patch]&.bytesize }
    assert_equal "left out to fit the size limit", state_files[1][:patch_omitted]
    assert_equal [ nil, :too_large, nil ], result.files.map(&:skipped)
  end

  test "asks about at most MAX_FILE_QUESTIONS files" do
    files = (PrReviewDecider::MAX_FILE_QUESTIONS + 2).times.map { |i| FakeGithub.file("f#{i}.rb", "+#{i}") }
    jev = FakeJev.new({ "choice" => "no", "probabilities" => {}, "confidence" => 0.5 })

    result = PrReviewDecider.new(github: FakeGithub.new(files: files), jev: jev).decide("acme/web", 7)

    assert_equal PrReviewDecider::MAX_FILE_QUESTIONS + 1, jev.calls.sole[:questions].size
    assert_equal [ :too_many, :too_many ], result.files.last(2).map(&:skipped)
    assert_not result.diff_truncated
  end

  test "rejects answers outside the three options" do
    jev = FakeJev.new({ "choice" => "maybe", "probabilities" => {}, "confidence" => 0.5 })

    assert_raises(Jev::Client::Error) { PrReviewDecider.new(github: FakeGithub.new, jev: jev).decide("acme/web", 7) }
  end

  test "a pull request too big for Jev raises TooLarge with the pull request" do
    jev = Object.new
    def jev.ask(**) = raise(Jev::Client::TooLarge, "too big")

    error = assert_raises(PrReviewDecider::TooLarge) { PrReviewDecider.new(github: FakeGithub.new, jev: jev).decide("acme/web", 7) }
    assert_equal "abc123", error.pull_request.head_sha
  end

  test "a sent diff gives Jev the same input as the same pull request from GitHub" do
    files = [ FakeGithub.file("app/auth.rb", "+token check"), FakeGithub.file("logo.png", nil), FakeGithub.file("README.md", "+typo") ]
    answer = { "choice" => "llm_enough", "probabilities" => {}, "confidence" => 0.6 }
    github_jev, payload_jev = FakeJev.new(answer), FakeJev.new(answer)
    github = FakeGithub.new(files: files)
    pr = github.pull_request("acme/web", 7).with(additions: 3, deletions: 3, changed_files: 3)
    diff = DiffPayload.new(repository: "acme/web", title: pr.title, description: pr.body, base_branch: pr.base_ref, head_branch: pr.head_ref,
                           files: files.map(&:to_h))

    PrReviewDecider.new(github: github, jev: github_jev).decide("acme/web", 7, pull_request: pr)
    result = PrReviewDecider.new(github: nil, jev: payload_jev).decide(diff.repository, nil, pull_request: diff.pull_request, files: diff.files)

    assert_equal github_jev.calls.sole[:questions], payload_jev.calls.sole[:questions]
    assert_equal github_jev.calls.sole[:state].except(:author), payload_jev.calls.sole[:state].except(:author)
    assert_nil payload_jev.calls.sole[:state][:author]
    assert_equal [ nil, :no_patch, nil ], result.files.map(&:skipped)
  end

  test "a sent diff is budgeted and skipped like a pull request" do
    half = PrReviewDecider::MAX_DIFF_BYTES / 2
    diff = DiffPayload.new(files: [ { filename: "a.rb", patch: "+" * half }, { filename: "big.rb", patch: "+" * (half + 1) },
                                    { filename: "logo.png" }, *(PrReviewDecider::MAX_FILE_QUESTIONS).times.map { |i| { filename: "f#{i}.rb", patch: "+#{i}" } } ])
    jev = FakeJev.new({ "choice" => "no", "probabilities" => {}, "confidence" => 0.5 })

    result = PrReviewDecider.new(github: nil, jev: jev).decide(nil, nil, pull_request: diff.pull_request, files: diff.files)

    assert result.diff_truncated
    assert_equal [ nil, :too_large, :no_patch ], result.files.first(3).map(&:skipped)
    assert_equal [ :too_many ], result.files.last(1).map(&:skipped)
  end

  test "a sent diff too big for Jev raises TooLarge without a pull request number" do
    jev = Object.new
    def jev.ask(**) = raise(Jev::Client::TooLarge, "too big")
    diff = DiffPayload.new(files: [ { filename: "a.rb", patch: "+a" } ])

    error = assert_raises(PrReviewDecider::TooLarge) do
      PrReviewDecider.new(github: nil, jev: jev).decide(nil, nil, pull_request: diff.pull_request, files: diff.files)
    end
    assert_equal diff.pull_request, error.pull_request
    assert_equal "This diff is too big for Jev to read in one go.", error.message
  end

  # A member answering every question with these probabilities (yes, llm_enough, no), or raising error.
  def member(probabilities = nil, model: "member-1", error: nil)
    member = Object.new
    member.define_singleton_method(:ask) do |questions:, **|
      raise error if error

      answer = { "probabilities" => PrReviewDecider::CHOICES.keys.zip(probabilities).to_h,
                 "choice" => PrReviewDecider::CHOICES.keys[probabilities.index(probabilities.max)], "confidence" => probabilities.max }
      Jev::Client::Response.new(model: model, answers: questions.keys.to_h { |id| [ id, answer ] }, usage: { "input_tokens" => 7 })
    end
    member
  end

  class FakeWriter
    attr_reader :prompts

    def initialize(text = "Two judges lean no.", error: nil) = (@text, @error, @prompts = text, error, [])

    def write(prompt)
      @prompts << prompt
      raise @error if @error

      @text
    end
  end

  test "the board averages its members' probabilities instead of counting their votes" do
    # Two members lean weakly towards no review; one is sure an LLM review is needed. Counting votes would say
    # "no"; the average (yes 0.12, llm 0.57, no 0.32) says "llm_enough".
    board = { others: { "openai" => member([ 0.15, 0.40, 0.45 ]), "gemini" => member([ 0.05, 0.90, 0.05 ]) } }

    result = PrReviewDecider.new(github: FakeGithub.new, jev: member([ 0.15, 0.40, 0.45 ], model: "jev-1.14.0"), **board).decide("acme/web", 7)

    assert_equal "llm_enough", result.decision.choice
    assert_in_delta 0.5667, result.decision.confidence, 0.0001
    assert_in_delta 0.3167, result.decision.probabilities["no"], 0.0001
    assert_equal %w[no no llm_enough], result.votes.values.map(&:choice)
    assert_equal "llm_enough", result.files.sole.decision.choice
    assert_equal({ "jev" => "no", "openai" => "no", "gemini" => "llm_enough" }, result.files.sole.votes)
  end

  test "the board never says no review while a member rates a human review above half" do
    board = { others: { "openai" => member([ 0.02, 0.03, 0.95 ]), "gemini" => member([ 0.02, 0.03, 0.95 ]) } }

    result = PrReviewDecider.new(github: FakeGithub.new, jev: member([ 0.55, 0.05, 0.40 ]), **board).decide("acme/web", 7)

    assert_operator result.decision.probabilities["no"], :>, result.decision.probabilities["llm_enough"]
    assert_equal "llm_enough", result.decision.choice

    calm = PrReviewDecider.new(github: FakeGithub.new, jev: member([ 0.50, 0.10, 0.40 ]), **board).decide("acme/web", 7)
    assert_equal "no", calm.decision.choice # exactly half isn't above half
  end

  test "a member that fails is left out and its error is kept with the votes" do
    board = { others: { "openai" => member(error: Openai::DecisionsClient::Error.new("Couldn't reach OpenAI (TimeoutError).")),
                        "gemini" => member([ 0.1, 0.2, 0.7 ]) } }
    jev = member([ 0.6, 0.3, 0.1 ], model: "jev-1.14.0")

    result = PrReviewDecider.new(github: FakeGithub.new, jev: jev, **board).decide("acme/web", 7) { |usage| @usage = usage }

    # Jev and Gemini average (0.35, 0.25, 0.4): "no" leads, but Jev rates a human review at 0.6.
    assert_equal "llm_enough", result.decision.choice
    assert_equal({ "input_tokens" => 7 }, @usage)
    assert_equal "Couldn't reach OpenAI (TimeoutError).", result.votes["openai"]
    assert_equal %w[jev openai gemini], result.votes.keys
  end

  test "the board decides without Jev when Jev fails, and reports Jev's error when nobody answers" do
    jev = member(error: Jev::Client::Unavailable.new("Jev is busy right now (HTTP 529)."))
    board = { others: { "openai" => member([ 0.1, 0.8, 0.1 ]) } }

    result = PrReviewDecider.new(github: FakeGithub.new, jev: jev, **board).decide("acme/web", 7)
    assert_equal "llm_enough", result.decision.choice
    assert_equal({}, result.usage)

    error = assert_raises(Jev::Client::Unavailable) do
      PrReviewDecider.new(github: FakeGithub.new, jev: jev, others: { "openai" => member(error: Openai::DecisionsClient::Error.new("down")) }).decide("acme/web", 7)
    end
    assert_equal "Jev is busy right now (HTTP 529).", error.message
  end

  test "too big for Jev is too big for the board, whatever the others say" do
    jev = member(error: Jev::Client::TooLarge.new("too big"))

    assert_raises(PrReviewDecider::TooLarge) do
      PrReviewDecider.new(github: FakeGithub.new, jev: jev, others: { "openai" => member([ 0.1, 0.8, 0.1 ]) }).decide("acme/web", 7)
    end
  end

  test "the writer explains how the board decided, from facts about the votes and split files, without the PR itself" do
    writer = FakeWriter.new("The safety rule raised No review to LLM review. Jev and OpenAI split on README.md.\nA third sentence.")
    # Jev leans no (60%); OpenAI wants a human (55%). The average favors no (45%), but OpenAI's 55% for human
    # triggers the safety rule, so the verdict is LLM review, which no member picked.
    board = { others: { "openai" => member([ 0.55, 0.15, 0.3 ]), "gemini" => member(error: Gemini::DecisionsClient::Error.new("down")) }, writer: writer }

    result = PrReviewDecider.new(github: FakeGithub.new, jev: member([ 0.1, 0.3, 0.6 ]), **board).decide("acme/web", 7)

    assert_equal "The safety rule raised No review to LLM review. Jev and OpenAI split on README.md.", result.summary
    prompt = writer.prompts.sole
    assert_not_includes prompt, "Fix README typo"
    data = JSON.parse(prompt[/\{.*\}/m])
    assert_equal [ "LLM review", "No review", "0 of 2", [ "Gemini" ], "Jev", "OpenAI" ],
                 data.values_at("verdict", "safety_rule_raised_it_from", "agreeing_with_verdict", "did_not_answer", "most_certain", "least_certain")
    assert_not data.key?("average_lead_over_runner_up")
    assert_equal({ "vote" => "Human review", "probabilities" => { "Human review" => "55%", "LLM review" => "15%", "No review" => "30%" } }, data.dig("votes", "OpenAI"))
    assert_equal [ { "file" => "README.md", "votes_on_this_file" => { "Jev" => "No review", "OpenAI" => "Human review" }, "file_verdict" => "LLM review" } ],
                 data["files_where_judges_split"]

    failing = { others: board[:others], writer: FakeWriter.new(error: Anthropic::Client::Error.new("down")) }
    result = PrReviewDecider.new(github: FakeGithub.new, jev: member([ 0.1, 0.3, 0.6 ]), **failing).decide("acme/web", 7)
    assert_nil result.summary
    assert_equal "llm_enough", result.decision.choice
  end

  test "a unanimous board gives the writer its lead and no facts about things that didn't happen" do
    writer = FakeWriter.new("All three chose Human review, OpenAI the most certain at 70%. Gemini was the least certain at 50%, " \
                            "and no judge rated No review highly, so the safety rule did not apply. The safety rule never came into play.")
    board = { others: { "openai" => member([ 0.7, 0.2, 0.1 ]), "gemini" => member([ 0.5, 0.4, 0.1 ]) }, writer: writer }

    result = PrReviewDecider.new(github: FakeGithub.new, jev: member([ 0.6, 0.3, 0.1 ]), **board).decide("acme/web", 7)

    # The rule didn't change the verdict, so the summary loses what Haiku said about it but keeps the rest.
    assert_equal "All three chose Human review, OpenAI the most certain at 70%. Gemini was the least certain at 50%, and no judge rated No review highly.",
                 result.summary

    data = JSON.parse(writer.prompts.sole[/\{.*\}/m])
    # Averages: human 60%, LLM 30%, no 10%.
    assert_equal({ "option" => "LLM review", "points" => 30 }, data["average_lead_over_runner_up"])
    assert_equal [ "OpenAI", "Gemini" ], data.values_at("most_certain", "least_certain")
    assert_equal [ "Human review", "3 of 3" ], data.values_at("verdict", "agreeing_with_verdict")
    assert_empty data.keys & %w[safety_rule_raised_it_from majority_voted_otherwise did_not_answer files_where_judges_split]
  end

  test "the writer learns when the average overruled the majority" do
    writer = FakeWriter.new
    # Two members lean weakly towards a human review; Jev is sure an LLM review is enough. Averages: human 40%,
    # LLM 43%, no 17%, so LLM review wins although two of three voted for a human.
    board = { others: { "openai" => member([ 0.45, 0.4, 0.15 ]), "gemini" => member([ 0.45, 0.35, 0.2 ]) }, writer: writer }

    PrReviewDecider.new(github: FakeGithub.new, jev: member([ 0.3, 0.55, 0.15 ]), **board).decide("acme/web", 7)

    data = JSON.parse(writer.prompts.sole[/\{.*\}/m])
    assert_equal "LLM review", data["verdict"]
    assert_equal [ "Jev", nil ], data.values_at("most_certain", "least_certain") # OpenAI and Gemini tie at 45%
    assert_equal({ "option" => "Human review", "judges" => %w[OpenAI Gemini] }, data["majority_voted_otherwise"].slice("option", "judges"))
  end
end
