# frozen_string_literal: true

require "json"
require "open3"
require "tmpdir"
require "yaml"

RSpec.describe "Stuck deploy detection" do
  def detect(*generations, attempt: 2, completed_at: "2020-01-01T11:30:00Z", state: "SUCCESS")
    workflow = YAML.safe_load_file(File.expand_path("../.github/workflows/stuck-deploy.yml", __dir__))
    step = workflow.dig("jobs", "detect", "steps").find { |s| s["id"] == "detect" }
    stubs = <<~'BASH'
      curl() { cat served.json; }
      gh() {
        case "$1 $2" in
          "api graphql") cat deployments.json ;;
          "api repos/Homebrew/formulae.brew.sh/actions/jobs/"*) jq -r "$4" "job-${2##*/}.json" ;;
          "run download")
            mkdir -p api/internal
            cp "$3-$5.json" api/internal/packages.x86_64_linux.jws.json || return 1
            tar -cf "$RUNNER_TEMP/artifact.tar" ./api/internal/packages.x86_64_linux.jws.json ;;
          *) return 1 ;;
        esac
      }
    BASH
    Dir.mktmpdir do |dir|
      api = ->(time) { { payload: { metadata: { generated_at: time.to_i } }.to_json }.to_json }
      File.write(File.join(dir, "served.json"), api.call(Time.utc(2020, 1, 1, 10, 15)))
      deployments = generations.each_with_index.map do |time, i|
        run = 100 + i
        job = 200 + i
        File.write(File.join(dir, "job-#{job}.json"), { run_id: run, run_attempt: attempt }.to_json)
        File.write(File.join(dir, "#{run}-github-pages-#{attempt}.json"), api.call(Time.utc(2020, 1, 1, *time)))
        status = {
          state:, createdAt: completed_at,
          logUrl: "https://github.com/Homebrew/formulae.brew.sh/actions/runs/#{run}/job/#{job}",
        }
        { ref: { name: "main" }, statuses: { nodes: [{ state: "INACTIVE" }, status] } }
      end
      File.write(File.join(dir, "deployments.json"), {
        data: { repository: { deployments: { nodes: deployments } } },
      }.to_json)
      output = File.join(dir, "output")
      env = step.fetch("env").slice("SETTLE_SECONDS", "STUCK_AFTER_MISSED_DEPLOYS").transform_values(&:to_s).merge(
        "GITHUB_OUTPUT"           => output,
        "GITHUB_RUN_ID"           => "123",
        "GITHUB_REPOSITORY"       => "Homebrew/formulae.brew.sh",
        "GITHUB_REPOSITORY_OWNER" => "Homebrew",
        "RUNNER_TEMP"             => dir,
      )
      _, stderr, status = Open3.capture3(env, "bash", "-c", stubs + step.fetch("run"), chdir: dir)
      expect(status).to be_success, stderr
      File.readlines(output, chomp: true)
    end
  end

  it "counts fresh generations deployed by full re-runs of older workflows" do
    expect(detect([11, 2], [11, 17])).to include("stuck=true")
  end

  it "ignores issue-only re-runs whose deployments still contain the old or served generation" do
    expect(detect([10, 0], [10, 15], attempt: 1)).to include("stuck=false")
  end

  it "requires two deployed generations newer than the served one" do
    expect(detect([10, 15], [11, 17])).to include("stuck=false")
  end

  it "waits for successful deployments to settle" do
    expect(detect([11, 2], [11, 17], completed_at: Time.now.utc.strftime("%FT%TZ"))).to include("stuck=false")
    expect(detect([11, 2], [11, 17], state: "FAILURE")).to include("stuck=false")
  end
end

RSpec.describe "Stuck deploy nudge" do
  def proposal_output(pull_requests)
    workflow = YAML.safe_load_file(File.expand_path("../.github/workflows/stuck-deploy.yml", __dir__))
    step = workflow.dig("jobs", "nudge", "steps").find { |s| s["id"] == "nudge" }
    stubs = <<~'BASH'
      git() {
        [[ "$1" == ls-remote ]] || return 1
        echo "abc123 refs/heads/${BRANCH}"
      }
      gh() {
        if [[ "$*" == "auth setup-git" ]]; then return 0; fi
        [[ "$1" == api && "$*" == *"head=Homebrew:${BRANCH}"* && "$*" == *"state=all"* ]] || return 1
        jq -r "${@: -1}" <<<"$PULL_REQUESTS"
      }
    BASH
    Dir.mktmpdir do |dir|
      output = File.join(dir, "output")
      File.write(output, "")
      env = {
        "BRANCH"                  => "deploy-nudge-123",
        "GITHUB_REPOSITORY"       => "Homebrew/formulae.brew.sh",
        "GITHUB_REPOSITORY_OWNER" => "Homebrew",
        "GITHUB_OUTPUT"           => output,
        "PULL_REQUESTS"           => pull_requests,
      }
      _, stderr, status = Open3.capture3(env, "bash", "-c", stubs + step.fetch("run"), chdir: dir)
      expect(status).to be_success, stderr
      File.read(output)
    end
  end

  it "retries PR creation when the branch was pushed but no PR was opened" do
    expect(proposal_output("[]")).to eq("branch=deploy-nudge-123\n")
  end

  it "suppresses a second PR when the first was closed" do
    expect(proposal_output('[{"number":42,"state":"closed"}]')).to be_empty
  end
end
