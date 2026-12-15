# Coalesces ordinary requests across processes with a short SQLite transaction, then
# releases the write lock before any network calls. Explicit fresh requests are separate.
#
# A diff sent without a pull request (DiffPayload) goes through the same reservation and allowance check
# with no user or repository: call_for_diff reuses or records an API verdict (PrAssessment with source "api"),
# keyed by the diff's hash.
class PrAssessmentCreator
  class InProgress < StandardError
    def initialize
      super("A verdict for this commit is already being prepared. Open the pull request again in a moment.")
    end
  end
  class NotAllowed < StandardError
    attr_reader :denial

    def initialize(denial)
      @denial = denial
      super(denial.message)
    end
  end

  # ip_digest: JevRequest.ip_digest of an anonymous caller, for the API's per-IP allowance.
  # others and writer: the rest of the decision board (PrReviewDecider.board).
  def initialize(user:, repository:, github:, jev:, others: {}, writer: nil, fresh: false, ip_digest: nil)
    @user, @repository, @github, @jev, @fresh, @ip_digest = user, repository, github, jev, fresh, ip_digest
    @others, @writer = others, writer
  end

  def call(pull_request)
    @pull_request = pull_request
    run
  end

  def call_for_diff(payload)
    @diff = payload
    @pull_request = payload.pull_request
    run
  end

  private
    def run
      reserved = reserve
      return reserved unless reserved.is_a?(JevRequest)

      @request = reserved
      perform
    end

    def reserve
      JevRequest.transaction do
        unless @fresh
          if (saved = saved_verdict)
            return saved
          end
          if !@diff && @repository.oversized_pull_requests.for_head(@pull_request).exists?
            raise PrReviewDecider::TooLarge, @pull_request
          end
        end

        pending = JevRequest.where(**request_key, fresh: false, state: "pending")
        pending.where(created_at: ..JevRequest::RESERVATION_LIFETIME.ago).update_all(state: "failed")
        raise InProgress if !@fresh && pending.exists?
        if (denial = JevAllowance.new(@user, ip_digest: @ip_digest).denial)
          raise NotAllowed, denial
        end

        JevRequest.create!(**request_key, user: @user, fresh: @fresh, source: @diff ? "api" : "web", ip_digest: @ip_digest)
      end
    rescue ActiveRecord::RecordNotUnique
      raise InProgress
    end

    # What one Jev request is about: a pull request's commit, or a sent diff.
    def request_key
      if @diff
        { diff_sha256: @diff.sha256 }
      else
        { repository: @repository, pr_number: @pull_request.number, head_sha: @pull_request.head_sha }
      end
    end

    def saved_verdict
      if @diff
        PrAssessment.api.live.where(diff_sha256: @diff.sha256).recent.first
      else
        @repository.pr_assessments.for_head(@pull_request).recent.first
      end
    end

    def perform
      files = @diff ? @diff.files : current_pull_request_files

      @request.update!(sent_at: Time.current)
      result = PrReviewDecider.new(github: @github, jev: @jev, others: @others, writer: @writer).decide(@diff ? @diff.repository : @repository.full_name, @pull_request.number,
        pull_request: @pull_request, files: files) do |usage|
        # Account for a paid response even if its answers turn out to be invalid.
        @request.update!(input_tokens: usage["input_tokens"].to_i, output_tokens: usage["output_tokens"].to_i)
      end
      return record_diff_verdict(result) if @diff

      JevRequest.transaction do
        @request.reload # The requester may have deleted their account during the network call.
        assessment = PrAssessment.from_result(user: @request.user, repository: @repository, result: result)
        assessment.jev_request = @request
        assessment.save!
        @request.update!(state: "succeeded")
        assessment
      end
    rescue PrReviewDecider::TooLarge
      JevRequest.transaction do
        OversizedPullRequest.record!(repository: @repository, pull_request: @pull_request) unless @diff
        @request.update!(state: "oversized")
      end
      raise
    rescue StandardError
      @request.update!(state: "failed")
      raise
    end

    def current_pull_request_files
      files = @github.pull_request_files(@repository.github_id, @pull_request.number)
      current = @github.pull_request(@repository.github_id, @pull_request.number)
      unless current.head_sha == @pull_request.head_sha
        raise Github::Client::Error, "The pull request changed while its diff was loading. Open it again to assess the new commit."
      end

      files
    end

    def record_diff_verdict(result)
      JevRequest.transaction do
        assessment = PrAssessment.from_diff_result(diff: @diff, result: result)
        assessment.jev_request = @request
        assessment.save!
        @request.update!(state: "succeeded")
        assessment
      end
    end
end
