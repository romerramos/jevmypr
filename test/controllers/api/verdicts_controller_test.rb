require "test_helper"

class Api::VerdictsControllerTest < ActionDispatch::IntegrationTest
  DIFF = { title: "Fix login redirect", repository: "acme/web",
           files: [ { filename: "app/controllers/sessions_controller.rb", status: "modified", patch: "@@ -1 +1 @@\n-old\n+new" } ] }.freeze

  setup { Api::VerdictsController.cache_store.clear }

  def post_diff(body = DIFF, **options)
    post api_verdicts_path, params: body.is_a?(String) ? body : body.to_json, headers: { "Content-Type" => "application/json" }, **options
  end

  test "returns a compact verdict for a diff with no session, cookie or API key" do
    stub_jev(choice: "yes", probabilities: { "yes" => 0.72, "llm_enough" => 0.2, "no" => 0.08 })

    post_diff

    assert_response :success
    saved = PrAssessment.api.sole
    no_answer = { "model" => nil, "verdict" => nil, "confidence" => nil }
    assert_equal({ "verdict" => "human", "confidence" => 0.72, "summary" => nil, "diff_truncated" => false, "url" => verdict_url(saved.token),
                   "votes" => { "jev" => { "model" => "jev-1.13.0", "verdict" => "human", "confidence" => 0.72 },
                                "openai" => no_answer, "gemini" => no_answer },
                   "files" => [ { "filename" => "app/controllers/sessions_controller.rb", "verdict" => "human",
                                  "votes" => { "jev" => "human", "openai" => nil, "gemini" => nil } } ] }, response.parsed_body)
    assert_match %r{\Ahttp://www.example.com/verdicts/[1-9A-HJ-NP-Za-km-z]{24}\z}, response.parsed_body["url"]
    assert_nil response.cookies["session_id"]
    assert_requested :post, Jev::Client::URL, times: 1
    assert_not_requested :any, /api\.github\.com/

    request = JevRequest.order(:id).last
    assert_equal [ nil, nil, nil, nil, "succeeded", 10, 2 ],
                 request.values_at(:user_id, :repository_id, :pr_number, :head_sha, :state, :input_tokens, :output_tokens)
    assert_equal [ "api", DiffPayload.new(DIFF).sha256, JevRequest.ip_digest("127.0.0.1") ], request.values_at(:source, :diff_sha256, :ip_digest)

    # Saved without an owner or a pull request, only its title, counts, file metadata and verdicts.
    saved = PrAssessment.find_by!(jev_request: request)
    assert_equal [ "api", nil, nil, nil, nil, nil, "Fix login redirect", "yes" ],
                 saved.values_at(:source, :user_id, :repository_id, :repo_full_name, :pr_number, :pr_url, :pr_title, :choice)
    assert_equal request.diff_sha256, saved.diff_sha256
    assert_match(/\A[1-9A-HJ-NP-Za-km-z]{24}\z/, saved.token)
    assert_in_delta PrAssessment::API_LIFETIME.from_now, saved.expires_at, 5
    assert_not saved.files.sole.key?("patch")
  end

  test "the decision board votes, and the verdict comes with its summary" do
    stub_jev(choice: "yes", probabilities: { "yes" => 0.6, "llm_enough" => 0.3, "no" => 0.1 })
    stub_board(openai: [ 0.7, 0.2, 0.1 ], gemini: [ 0.2, 0.7, 0.1 ], summary: "Jev and OpenAI want a human on this login change.")

    post_diff

    assert_response :success
    assert_equal [ "human", 0.5, "Jev and OpenAI want a human on this login change." ], response.parsed_body.values_at("verdict", "confidence", "summary")
    assert_equal({ "jev" => { "model" => "jev-1.13.0", "verdict" => "human", "confidence" => 0.6 },
                   "openai" => { "model" => "gpt-6-luna", "verdict" => "human", "confidence" => 0.7 },
                   "gemini" => { "model" => "gemini-decision-2", "verdict" => "llm", "confidence" => 0.7 } }, response.parsed_body["votes"])
    assert_equal({ "jev" => "human", "openai" => "human", "gemini" => "llm" }, response.parsed_body["files"].sole["votes"])
    saved = PrAssessment.api.sole
    assert_equal %w[yes yes llm_enough], saved.votes.values_at("jev", "openai", "gemini").map { |vote| vote["choice"] }
    assert_equal [ "jev-1.13.0", "gpt-6-luna", "gemini-decision-2" ], saved.votes.values.map { |vote| vote["model"] }
    assert_equal({ "jev" => "yes", "openai" => "yes", "gemini" => "llm_enough" }, saved.files.sole["votes"])
    assert_equal [ 10, 2 ], saved.jev_request.values_at(:input_tokens, :output_tokens) # the allowance counts Jev's tokens

    assert_requested(:post, Openai::DecisionsClient::URL) do |request|
      body = JSON.parse(request.body)
      question = body["questions"].first
      body["model"] == "gpt-6-luna" && body.dig("input", 0, "content", 0, "type") == "input_json" &&
        body.dig("input", 0, "content", 0, "data", "title") == "Fix login redirect" &&
        question["name"] == PrReviewDecider::QUESTION_ID && question["choices"].map { |c| c["value"] } == %w[yes llm_enough no]
    end
    assert_requested(:post, Gemini::DecisionsClient::URL) do |request|
      body = JSON.parse(request.body)
      body["model"] == "gemini-decision-2" && JSON.parse(body["input"])["title"] == "Fix login redirect" &&
        body.dig("questions", PrReviewDecider::QUESTION_ID, "criteria").keys == %w[yes llm_enough no]
    end
    assert_requested(:post, Anthropic::Client::URL) do |request|
      body = JSON.parse(request.body)
      body["model"] == "claude-haiku-5-5" && body["thinking"] == { "type" => "disabled" }
    end

    get verdict_path(saved.token)
    assert_select "span", text: "Jev and OpenAI want a human on this login change."
    assert_select "#decision-board"
    assert_select "section[aria-labelledby=decision-board] p", text: "2 of 3 agree"
    assert_select "section[aria-labelledby=decision-board] li", text: /Gemini\s*Decisions API · gemini-decision-2.*LLM review\s*70%/m
  end

  test "the same diff sent again reuses its verdict without calling Jev" do
    stub_jev(choice: "no")

    post_diff
    travel JevAllowance::LIMITS.api_calls_window + 1.second # past the rate limit
    assert_no_difference [ -> { JevRequest.count }, -> { PrAssessment.count } ] do
      post_diff(DIFF.merge(title: "Another title"))
    end

    assert_response :success
    assert_equal "none", response.parsed_body["verdict"]
    assert_equal verdict_url(PrAssessment.api.sole.token), response.parsed_body["url"] # the same link
    assert_requested :post, Jev::Client::URL, times: 1
  end

  test "an expired verdict isn't reused" do
    stub_jev(choice: "no")

    post_diff
    travel PrAssessment::API_LIFETIME + 1.hour
    post_diff

    assert_response :success
    assert_requested :post, Jev::Client::URL, times: 2
    assert_equal 2, PrAssessment.api.count
  end

  test "files without a verdict say why" do
    diff = DIFF.merge(files: [ { filename: "logo.png", status: "added" }, *DIFF[:files] ])
    stub_request(:post, Jev::Client::URL).to_return(json_response({
      model: "jev-1.13.0", usage: {},
      answers: { PrReviewDecider::QUESTION_ID => { choice: "llm_enough", probabilities: { llm_enough: 0.6, no: 0.4 }, confidence: 0.6 },
                 "file_1" => { choice: "no", probabilities: { no: 0.6, llm_enough: 0.4 }, confidence: 0.6 } }
    }))

    post_diff(diff)

    assert_equal [ { "filename" => "logo.png", "verdict" => nil, "skipped" => "no_patch" },
                   { "filename" => "app/controllers/sessions_controller.rb", "verdict" => "none",
                     "votes" => { "jev" => "none", "openai" => nil, "gemini" => nil } } ], response.parsed_body["files"]
  end

  test "an invalid diff is refused before Jev is asked" do
    post_diff(DIFF.merge(files: [ { filename: "", status: "deleted" } ]))

    assert_response :unprocessable_content
    assert_equal "invalid_diff", response.parsed_body["error"]
    assert_includes response.parsed_body["details"], "files[0].status must be one of #{DiffPayload::STATUSES.to_sentence(last_word_connector: ' or ')}"
    assert_not_requested :post, Jev::Client::URL
  end

  test "a body that isn't JSON is a clear error" do
    post_diff(+"{not json")

    assert_response :bad_request
    assert_equal "invalid_json", response.parsed_body["error"]
  end

  test "a diff too big for Jev is a clear error" do
    stub_request(:post, Jev::Client::URL).to_return(json_response({ error_type: "max_tokens_exceeded" }, status: 400))

    post_diff

    assert_response :content_too_large
    assert_equal "too_large", response.parsed_body["error"]
    assert_equal "oversized", JevRequest.order(:id).last.state
  end

  test "a diff already being assessed is a conflict with Retry-After" do
    JevRequest.create!(source: "api", diff_sha256: DiffPayload.new(DIFF).sha256)

    post_diff

    assert_response :conflict
    assert_equal "in_progress", response.parsed_body["error"]
    assert_equal "120", response.headers["Retry-After"]
    assert_not_requested :post, Jev::Client::URL
  end

  test "pauses with Retry-After once the month's budget is spent" do
    JevRequest.create!(sent_at: Time.current, input_tokens: 1_000_000_000, state: "succeeded")

    post_diff

    assert_response :service_unavailable
    assert_equal "budget_paused", response.parsed_body["error"]
    assert_match "budget for this month is spent", response.parsed_body["message"]
    assert_operator response.headers["Retry-After"].to_i, :>, 0
    assert_not_requested :post, Jev::Client::URL
  end

  test "the API pauses once it has spent its share of the budget" do
    budget = JevAllowance::LIMITS.monthly_budget_usd * JevAllowance::LIMITS.api_budget_share
    JevRequest.create!(source: "api", sent_at: Time.current, state: "succeeded",
                       input_tokens: (budget / JevAllowance::LIMITS.usd_per_million_input_tokens * 1_000_000).ceil)

    post_diff

    assert_response :service_unavailable
    assert_equal "budget_paused", response.parsed_body["error"]
    assert_match "API's share", response.parsed_body["message"]
    assert_not_requested :post, Jev::Client::URL
  end

  test "an IP address over its daily cap gets 429 with Retry-After" do
    created_at = 2.hours.ago
    JevAllowance::LIMITS.api_daily_verdicts_per_ip.times do
      JevRequest.create!(source: "api", ip_digest: JevRequest.ip_digest("127.0.0.1"), sent_at: created_at, created_at: created_at, state: "succeeded")
    end

    post_diff

    assert_response :too_many_requests
    assert_equal "not_allowed", response.parsed_body["error"]
    assert_match "This IP address has used all", response.parsed_body["message"]
    assert_in_delta 22.hours, response.headers["Retry-After"].to_i, 5
    assert_not_requested :post, Jev::Client::URL
  end

  test "an oversized body is refused before it is read" do
    post_diff(+"x" * (Api::VerdictsController::MAX_BODY_BYTES + 1))

    assert_response :content_too_large
    assert_equal "body_too_large", response.parsed_body["error"]
    assert_not_requested :post, Jev::Client::URL
  end

  test "too many calls from one IP get 429" do
    stub_jev(choice: "no")

    JevAllowance::LIMITS.api_calls_per_ip.times { post_diff }
    assert_response :success
    post_diff

    assert_response :too_many_requests
    assert_equal "rate_limited", response.parsed_body["error"]
    assert_equal "120", response.headers["Retry-After"]
  end
end
