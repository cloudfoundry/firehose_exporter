#!/usr/bin/env bash
set -euo pipefail

: "${GITHUB_REPOSITORY:?}" "${HEAD_SHA:?}"

# Find the unique ready Dependabot PR whose current head is the tested commit.
# Reject malformed API responses rather than silently skipping approval.
pr_pages=$(gh api --paginate --slurp "repos/$GITHUB_REPOSITORY/commits/$HEAD_SHA/pulls?per_page=100")
pr_numbers=$(jq -c --arg repo "$GITHUB_REPOSITORY" --arg sha "$HEAD_SHA" '
  if type != "array" or length == 0 or any(.[]; type != "array") then
    error("Invalid pull request list response")
  else
    [ .[][] |
      if (.number | type) != "number" or (.state | type) != "string" or (.draft | type) != "boolean"
        or (.user.login | type) != "string" or (.head.sha | type) != "string" then
        error("Invalid pull request in list response")
      else
        select(.state == "open" and .draft == false and .user.login == "dependabot[bot]")
        | select(.head.repo.full_name == $repo and .base.repo.full_name == $repo)
        | select(.head.sha == $sha) | .number
      end ]
  end' <<<"$pr_pages")

if [[ $(jq 'length' <<<"$pr_numbers") != 1 ]]; then
  echo "No unique ready Dependabot PR matches the tested commit; skipping approval."
  exit 0
fi

number=$(jq -r '.[0]' <<<"$pr_numbers")
pr=$(gh api "repos/$GITHUB_REPOSITORY/pulls/$number")
eligible_pr=$(jq -r --arg sha "$HEAD_SHA" --arg repo "$GITHUB_REPOSITORY" '
  if (.state | type) != "string" or (.draft | type) != "boolean" or (.user.login | type) != "string"
    or (.head.sha | type) != "string" or (.commits | type) != "number" then
    error("Invalid pull request response")
  else
    (.state == "open" and .draft == false and .user.login == "dependabot[bot]")
    and (.head.sha == $sha and .head.repo.full_name == $repo)
    and (.base.repo.full_name == $repo and .commits > 0)
  end' <<<"$pr")
if [[ $eligible_pr != true ]]; then
  echo "PR is no longer eligible after the test run; skipping approval."
  exit 0
fi

# Reject human or unverified commits and changes made since the test run.
commit_pages=$(gh api --paginate --slurp "repos/$GITHUB_REPOSITORY/pulls/$number/commits?per_page=100")
commit_count=$(jq -r '.commits' <<<"$pr")
eligible_commits=$(jq -r --argjson count "$commit_count" --arg sha "$HEAD_SHA" '
  if type != "array" or length == 0 or any(.[]; type != "array") then
    error("Invalid commit list response")
  else
    [ .[][] ] |
    if any(.[]; (.sha | type) != "string" or (.commit.verification.verified | type) != "boolean") then
      error("Invalid commit in list response")
    else
      (length == $count and .[-1].sha == $sha)
      and all(.[]; .author.login == "dependabot[bot]"
        and (.committer.login == "dependabot[bot]" or .committer.login == "web-flow")
        and .commit.verification.verified)
    end
  end' <<<"$commit_pages")
if [[ $eligible_commits != true ]]; then
  echo "PR has unverified or non-Dependabot commits, or changed during validation; skipping approval."
  exit 0
fi

gh api --silent --method POST "repos/$GITHUB_REPOSITORY/pulls/$number/reviews" \
  -f event=APPROVE -f "commit_id=$HEAD_SHA"
gh pr merge "$number" --repo "$GITHUB_REPOSITORY" --auto --rebase --match-head-commit "$HEAD_SHA"
