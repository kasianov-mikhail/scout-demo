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
    guard run.pullRequests.count == 1, let reference = run.pullRequests.first else {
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
    guard let first = failures.first, failures.allSatisfy(\.unassigned) else {
        return
    }

    for job in failures {
        let annotations = try api("\(repo)/check-runs/\(job.id)/annotations")
        guard try decoder.decode([Annotation].self, from: annotations).contains(where: \.missingRunner) else {
            return
        }
    }

    let pr = try decoder.decode(PullRequest.self, from: api("\(repo)/pulls/\(reference.number)"))
    guard pr.state == "open", pr.head.repo?.fullName == repository else {
        return
    }
    guard pr.head.sha == run.headSha, pr.head.ref == run.headBranch else {
        return
    }

    let workflow = "\(repo)/actions/workflows/\(run.workflowId)"
    let recent = try api("\(workflow)/runs?event=pull_request&head_sha=\(run.headSha)&per_page=100")
    let runs = try decoder.decode(Runs.self, from: recent).workflowRuns
    guard let current = runs.first(where: { $0.headBranch == run.headBranch }), current.id == run.id else {
        return
    }
    guard current.runAttempt == run.runAttempt, current.conclusion == "failure" else {
        return
    }

    let retry = failures.count == 1 ? "\(repo)/actions/jobs/\(first.id)/rerun" : "\(endpoint)/rerun-failed-jobs"
    print("Retrying \(failures.count) unassigned jobs for PR #\(reference.number).")
    _ = try api(retry, method: "POST")
}

try retryBuild()
