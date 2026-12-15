# The decision board: each member's vote and a short written summary. Older verdicts were Jev's alone and keep
# empty votes and no summary.
class AddDecisionBoardToPrAssessments < ActiveRecord::Migration[8.1]
  def change
    add_column :pr_assessments, :votes, :json, default: {}, null: false
    add_column :pr_assessments, :summary, :text
  end
end
