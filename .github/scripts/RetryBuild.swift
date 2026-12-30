//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import Foundation

struct Event: Decodable {
    let workflowRun: Run
}

struct Runs: Decodable {
    let workflowRuns: [Run]
}

struct Run: Decodable {
    let event: String
    let path: String
    let workflowId: Int
    let id: Int
    let headSha: String
    let headBranch: String
    let runAttempt: Int
    let conclusion: String?
    let pullRequests: [Reference]

    struct Reference: Decodable {
        let number: Int
    }

    func matchesHead(in repository: String, decoder: JSONDecoder) throws -> Bool {
        switch event {
        case "push", "schedule", "workflow_dispatch":
            guard headBranch == "main" else {
                return false
            }

            let data = try api("repos/\(repository)/git/ref/heads/main")
            return try decoder.decode(GitRef.self, from: data).object.sha == headSha
        case "pull_request":
            guard pullRequests.count == 1, let reference = pullRequests.first else {
                return false
            }

            let data = try api("repos/\(repository)/pulls/\(reference.number)")
            let pr = try decoder.decode(PullRequest.self, from: data)
            return pr.state == "open" && pr.head.repo?.fullName == repository
                && pr.head.sha == headSha && pr.head.ref == headBranch
        default:
            return false
        }
    }

    var isAutomation: Bool {
        event == "schedule" || event == "workflow_dispatch"
    }

    func canRetryAutomation(in repository: String, page: Jobs) -> Bool {
        guard repository == "kasianov-mikhail/scout-demo", headBranch == "main" else {
            return false
        }
        guard page.totalCount == page.jobs.count else {
            return false
        }

        switch path {
        case ".github/workflows/testflight.yml":
            guard event == "workflow_dispatch", page.jobs.count == 1, let deploy = page.jobs.first else {
                return false
            }
            return deploy.name == "deploy" && deploy.unassigned
        case ".github/workflows/update-dependency.yml":
            guard page.jobs.count == 2, let check = page.jobs.first(where: { $0.name == "check" }) else {
                return false
            }
            guard let update = page.jobs.first(where: { $0.name == "update" }) else {
                return false
            }
            return (check.conclusion == "success" && update.unassigned)
                || (check.unassigned && update.conclusion == "skipped")
        default:
            return false
        }
    }
}

struct GitRef: Decodable {
    let object: Object

    struct Object: Decodable {
        let sha: String
    }
}

struct PullRequest: Decodable {
    let state: String
    let head: Branch

    struct Branch: Decodable {
        let sha: String
        let ref: String
        let repo: Repository?
    }

    struct Repository: Decodable {
        let fullName: String
    }
}

struct Annotation: Decodable {
    let message: String

    var missingRunner: Bool {
        message.contains("The job was not acquired by Runner of type hosted")
    }
}

struct Jobs: Decodable {
    let totalCount: Int
    let jobs: [Job]

    func recovered(_ job: Job) -> Bool {
        guard let separator = job.name.range(of: " / ", options: .backwards) else {
            return false
        }
        let attempt = job.name[separator.upperBound...]
        guard ["first", "second", "third"].contains(attempt) else {
            return false
        }

        let verdict = job.name[..<separator.lowerBound] + " / verdict"
        return jobs.contains { $0.name == verdict && $0.conclusion == "success" }
    }

    struct Job: Decodable {
        let id: Int
        let conclusion: String?
        let runnerName: String?
        let name: String
        let steps: [Step]?

        struct Step: Decodable {
            let name: String?
        }

        // A missing hosted runner can leave a cancelled job in a failed run.
        var unassigned: Bool {
            let failed = conclusion == "cancelled" || conclusion == "failure"
            return failed && runnerName?.isEmpty != false && steps?.isEmpty == true
        }
    }
}

func api(_ path: String, method: String = "GET") throws -> Data {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["gh", "api", "--method", method, path]
    process.standardOutput = output
    try process.run()

    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        exit(process.terminationStatus)
    }
    return data
}

func retryBuild() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let repository = environment["GITHUB_REPOSITORY"], let path = environment["GITHUB_EVENT_PATH"] else {
        throw CocoaError(.fileNoSuchFile)
    }

    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let event = try Data(contentsOf: URL(fileURLWithPath: path))
    let run = try decoder.decode(Event.self, from: event).workflowRun
    guard run.conclusion == "failure", run.runAttempt > 0 else {
        return
    }
    if repository == "kasianov-mikhail/scout-demo" && !run.isAutomation && run.path != ".github/workflows/build.yml" {
        return
    }

    let repo = "repos/\(repository)"
    let endpoint = "\(repo)/actions/runs/\(run.id)"
    let response = try api("\(endpoint)/attempts/\(run.runAttempt)/jobs?per_page=100")
    let page = try decoder.decode(Jobs.self, from: response)
    guard page.totalCount == page.jobs.count else {
        throw CocoaError(.fileReadCorruptFile)
    }

    let failures = page.jobs.filter { job in
        if ["success", "skipped", "neutral"].contains(job.conclusion) {
            return false
        }

        // Verdict jobs report upstream failures and run again with their dependencies.
        let gates = ["tests-gate", "api-gate", "contract-gate"]
        let lintGate = job.name == "lint" && job.steps?.contains { $0.name == "Require the check to pass" } == true
        let verdict = lintGate || gates.contains(job.name) || job.name.hasSuffix(" / verdict")
        return job.unassigned || repository != "kasianov-mikhail/scout" || !verdict
    }
    let pending = failures.filter { repository != "kasianov-mikhail/scout" || !page.recovered($0) }
    guard let first = pending.first, pending.allSatisfy(\.unassigned) else {
        return
    }

    if run.isAutomation {
        guard run.canRetryAutomation(in: repository, page: page) else {
            return
        }

        // A previous attempt may already have created a PR or uploaded a build.
        for attempt in 1..<run.runAttempt {
            let data = try api("\(endpoint)/attempts/\(attempt)/jobs?per_page=100")
            let previous = try decoder.decode(Jobs.self, from: data)
            guard run.canRetryAutomation(in: repository, page: previous) else {
                return
            }
        }
    }

    for job in pending {
        let annotations = try api("\(repo)/check-runs/\(job.id)/annotations")
        guard try decoder.decode([Annotation].self, from: annotations).contains(where: \.missingRunner) else {
            return
        }
    }

    guard try run.matchesHead(in: repository, decoder: decoder) else {
        return
    }

    let workflow = "\(repo)/actions/workflows/\(run.workflowId)"
    let filter = run.isAutomation ? "branch=main" : "event=\(run.event)&head_sha=\(run.headSha)"
    let recent = try api("\(workflow)/runs?\(filter)&per_page=100")
    let runs = try decoder.decode(Runs.self, from: recent).workflowRuns
    guard let current = runs.first(where: { $0.headBranch == run.headBranch }), current.id == run.id else {
        return
    }
    guard current.runAttempt == run.runAttempt, current.conclusion == "failure" else {
        return
    }

    // A grouped retry would also repeat checks with a successful verdict.
    let grouped = pending.count > 1 && pending.count == failures.count
    let retry = grouped ? "\(endpoint)/rerun-failed-jobs" : "\(repo)/actions/jobs/\(first.id)/rerun"
    print("Retrying \(grouped ? pending.count : 1) unassigned jobs for run \(run.id).")
    _ = try api(retry, method: "POST")
}

try retryBuild()
