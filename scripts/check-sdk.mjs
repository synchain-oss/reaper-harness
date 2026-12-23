// SPDX-License-Identifier: MIT
//
// The LUNA Builder SDK is proprietary: none of its files, code or documentation may enter this public repository, and
// developers of the LUNA preview have a copy of it next to the repository. Two kinds of evidence:
//   signs         work everywhere, CI and forks included, and name no file of the SDK: a path named like the SDK or its
//                 vendor; a package manifest that names either, or has a closed licence; a copyright notice of the vendor,
//                 in binary files too
//   a local copy  HARNESS_LUNA_SDK or git config harness.lunaSdk names a developer's own copy; then the content is
//                 compared with it as well: the same file under any name, a passage of it (RUN lines in a row, or one line as
//                 long as a bundle) or SHARED of its long lines. Only this finds an unmarked file, and nothing about the copy
//                 is printed or stored
// Text that only talks about the SDK is no finding, and a Markdown page may be named after it. So the signs do not see a
// renamed file or a Markdown page without a notice, nor the inside of a compressed archive with a neutral name.
//   node scripts/check-sdk.mjs [--root <dir>]                              the git-tracked worktree
//   node scripts/check-sdk.mjs [--root <dir>] --commits <rev-list args...>  every commit of the range: a pushed commit stays
//                                                                          public, also when a later one deletes the file
//   node scripts/check-sdk.mjs --self-test
// There is no list of exemptions. A false positive of sdk-name takes another name, one of the other rules another wording;
// once it is pushed that takes a new branch, since every commit of the range is read. Exit codes: 0 clean, 1 findings or a
// check that could not be done, 64 usage error.

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import * as kit from "./lib/check-kit.mjs";
import { cleanupTempDir, makeTempDir } from "./lib/safe-rm.mjs";

const { ROOT, UsageError, caseResult, decodeText, git, localSetting, tempRepo } = kit;

const RULES = {
    "sdk-name": "a path named like the LUNA Builder SDK or its vendor",
    "sdk-package": "a package manifest that names the SDK or its vendor, or has a closed licence",
    "sdk-notice": "a copyright notice of the SDK's vendor",
    "sdk-copy": "content of the local copy of the SDK",
};
// Both words in one name, or luna and a folder that is called just sdk: what else an own folder luna/ holds is no finding
const PRODUCT = /luna(?!r)[^/]*(?:sdk|builder)|sdk[^/]*luna(?!r)|luna(?!r).*\/sdk[\d._v-]*(?:\/|$)|(?:^|\/)sdk[\d._v-]*\/.*luna(?!r)/i;
const VENDOR = /universal[\s_.-]*audio|(?<![a-z])uaudio/i;
// A zip or tar file keeps the names of its entries readable
const ENTRY = /luna(?!r)[\w .@-]{0,40}(?:sdk|builder)[\w .@-]{0,40}\//i;
const FIELD = /"(name|author|publisher|license|copyright|homepage|repository|url)"\s*:\s*"([^"\n]*)"/gi;
const CLOSED = /^\s*(?:unlicensed|proprietary|commercial|see licen[cs]e)\b/i;
// What stands before the vendor in a notice (sign or word, years), not every sentence with both words in it
const CLAIM = /(?:copyright(?:text)?|\(c\)|©)(?:[\s\d,.:()"*#/|·–—-]|present|by\b|the\b)*$/i;
const SUBMODULE = "160000";
const SHARED = 5;
const MIN_FILE = 100;
const RUN = 8;
const RUN_CHARS = 120;
const BUNDLE_LINE = 500;

/** Whether a text has a copyright notice of the vendor. Only the text around each name is judged: cheap in any binary file. */
function hasNotice(text) {
    return [...text.matchAll(/universal(?:[\s*#/]|&nbsp;|<[^<>]{0,80}>)+audio/gi)].some((m) => {
        const before = text.slice(Math.max(0, m.index - 200), m.index).replace(/<[^<>]*>|&nbsp;/gi, " ").replace(/&(?:copy|#169|#xa9);/gi, "©");
        // "... is a trademark of <vendor>. All rights reserved." belongs into any document that names the product
        const reserved = /^[^]{0,40}all\s+rights\s+reserved/i.test(text.slice(m.index + m[0].length).slice(0, 80)) && !/trademark[^.]*$/i.test(before);
        return reserved || CLAIM.test(before);
    });
}

const digest = (data) => crypto.createHash("sha256").update(data).digest("hex");
const trimmed = (text) => text.split(/\r?\n/).map((l) => l.trim());
/** The lines of this repository's LICENSE: the MIT text is that of packages the SDK uses, too. */
const LICENCE = new Set(trimmed(kit.readText(path.join(ROOT, "LICENSE")) ?? ""));

/** What a text is compared by: its long lines, and the passages (hashes) of which a single one is no chance. */
function fragments(text) {
    const lines = trimmed(text).filter((l) => /\p{L}/u.test(l) && !LICENCE.has(l));
    const long = new Set(lines.filter((l) => l.length >= 40 && l.replace(/[^\p{L}]/gu, "").length >= 20));
    // Code may have short lines only, and a header on top is enough to change the hash of the file
    const runs = lines.map((_, i) => lines.slice(i, i + RUN)).filter((r) => r.length === RUN).map((r) => r.join("\n"));
    const passages = [...runs.filter((r) => r.length >= RUN_CHARS), ...lines.filter((l) => l.length >= BUNDLE_LINE)];
    return { long, passages: new Set(passages.map(digest)) };
}

/** Hash of a file, for text without regard to its line ends: git rewrites those. */
function fileKey(buf) {
    const text = decodeText(buf);
    return digest(text === null ? buf : text.replace(/\r/g, ""));
}

/**
 * What a local copy of the SDK is compared by. A folder that cannot be read throws, and so does one without text to compare
 * with (empty, or an archive nobody unpacked): configured but not compared is no pass.
 */
export function loadSdk(dir) {
    const sdk = { files: new Set(), long: new Set(), passages: new Set() };
    const seen = new Set();
    let readable = true;
    const walk = (at) => {
        const real = fs.realpathSync(at);
        if (seen.has(real)) return;
        seen.add(real);
        // The packages it brings along are open source, not the SDK
        for (const name of fs.readdirSync(at).filter((n) => !["node_modules", ".git"].includes(n))) {
            const to = path.join(at, name);
            const stat = fs.statSync(to); // follows links: what is behind one is part of the copy
            if (stat.isDirectory()) walk(to);
            if (!stat.isFile()) continue;
            const buf = fs.readFileSync(to);
            if (buf.length >= MIN_FILE) sdk.files.add(fileKey(buf));
            const { long, passages } = fragments(decodeText(buf) ?? "");
            for (const l of long) sdk.long.add(l);
            for (const p of passages) sdk.passages.add(p);
        }
    };
    try {
        walk(dir);
    } catch {
        readable = false; // the message of the error would name the folder or a file in it
    }
    if (!readable || !(sdk.long.size >= SHARED || sdk.passages.size)) throw new Error("the local copy of the SDK (HARNESS_LUNA_SDK, git config harness.lunaSdk) cannot be read or holds no text to compare with (unpack an archive)");
    return sdk;
}

export const SIGNS_ONLY = "signs only: no local copy of the SDK is named to compare with";

/** The local copy the machine names, null without one. */
export function localSdk(cwd, env = process.env) {
    const dir = localSetting("HARNESS_LUNA_SDK", "harness.lunaSdk", { env, cwd });
    return dir ? loadSdk(dir) : null;
}

/** The rules one file breaks. buf is null when there is no content (a submodule). */
export function inspectFile({ rel, buf = null }, sdk = null) {
    const found = [];
    const named = /\.md$/i.test(rel) ? path.posix.dirname(rel) : rel; // docs/luna-sdk.md is a page about it
    const text = buf && decodeText(buf);
    // Version resources of a Windows binary are UTF-16, at either alignment
    const views = !buf ? [] : text !== null ? [text] : [buf.toString("latin1"), buf.toString("utf16le"), buf.subarray(1).toString("utf16le")];
    if (PRODUCT.test(named) || VENDOR.test(named) || (text === null && views.some((v) => ENTRY.test(v)))) found.push("sdk-name");
    if (/^package\.json$/i.test(path.posix.basename(rel)) && text) {
        const names = ([, key, value]) => PRODUCT.test(value) || VENDOR.test(value) || (key.toLowerCase() === "license" && CLOSED.test(value));
        if ([...text.matchAll(FIELD)].some(names)) found.push("sdk-package");
    }
    if (views.some(hasNotice)) found.push("sdk-notice");
    if (sdk && buf) {
        const { long, passages } = fragments(text ?? "");
        const same = buf.length >= MIN_FILE && sdk.files.has(fileKey(buf));
        const passage = [...passages].some((p) => sdk.passages.has(p));
        if (same || passage || [...long].filter((l) => sdk.long.has(l)).length >= SHARED) found.push("sdk-copy");
    }
    return found;
}

const findings = (where, file, sdk) => inspectFile(file, sdk).map((id) => `  ${where}${file.rel} [${id}] ${RULES[id]}`);

/** The content of an entry, null for a submodule. Any other one git cannot read throws: not looked at is no pass. */
const blobOf = (mode, blob, cwd) => (mode === SUBMODULE ? null : git(["cat-file", "blob", blob], { cwd, raw: true }));

export function scanTree(root, sdk = null) {
    return git(["ls-files", "-s", "-z"], { cwd: root }).split("\0").filter(Boolean).flatMap((entry) => {
        const [, mode, blob, rel] = /^(\d+) (\S+) \d\t([\s\S]+)$/.exec(entry);
        let buf = null;
        try {
            buf = fs.readFileSync(path.join(root, rel));
        } catch {
            // deleted, a link to a folder or not readable: what the index holds counts
        }
        return findings("", { rel, buf: buf ?? blobOf(mode, blob, root) }, sdk);
    });
}

/** Every file a commit adds or changes, read whole; a merge commit is judged by what it brings in relative to its first parent. */
export function scanSdkCommits(revArgs, cwd, sdk = null) {
    const out = [];
    for (const line of git(["rev-list", "--parents", ...revArgs], { cwd }).split("\n").filter(Boolean)) {
        const [sha, first, ...more] = line.split(" ");
        const range = more.length ? [first, sha] : ["--root", "--no-commit-id", sha];
        const raw = git(["diff-tree", "-r", "-z", "--no-renames", "--diff-filter=AMT", ...range], { cwd }).split("\0");
        for (let i = 0; i + 1 < raw.length; i += 2) {
            const [, mode, , blob] = raw[i].split(" ");
            out.push(...findings(`${sha.slice(0, 7)} `, { rel: raw[i + 1], buf: blobOf(mode, blob, cwd) }, sdk));
        }
    }
    return out;
}

/** What ci.yml has to run, so that dropping a call turns the self-test red. */
export const ciErrors = (ci) =>
    ["", ' --commits "$BASE_SHA..$HEAD_SHA"', ' --commits "$BEFORE..$AFTER"']
        .map((args) => `node scripts/check-sdk.mjs${args}`)
        .filter((call) => !ci.split(/\r?\n/).some((l) => l.trim().replace(/^run: /, "") === call));

export function selfTest() {
    const cases = [];
    const t = (label, bad, flagged) => cases.push({ label, bad, passed: bad ? !!flagged : !flagged });
    const vendor = "Universal Audio"; // the fixtures are put together with it: a whole notice in this file would be a finding
    const has = (id, rel, content = "x\n", sdk = null) => inspectFile({ rel, buf: Buffer.from(content) }, sdk).includes(id);
    const doc = `LUNA is a trademark of ${vendor}, Inc. The LUNA Builder SDK is proprietary: get a copy of your own.\nA copyright line of ${vendor} is a finding.\n`;

    for (const dir of ["luna-builder-sdk", "tools/LunaBuilderSDK_1.2", "vendor/Luna SDK/lib", "sdk_luna", "third-party/luna/sdk/x", "luna/sdk-1.2", "sdk/luna", "luna-builder", "vendor/UniversalAudio", "deps/@uaudio/x"]) {
        t(`name: a folder ${dir}`, true, has("sdk-name", `${dir}/a.md`));
    }
    for (const rel of ["downloads/luna-builder-sdk-1.2.tar.zst", "docs/LunaBuilderSDK.d.ts", "UniversalAudio.dll"]) t(`name: a file ${rel}`, true, has("sdk-name", rel));
    for (const rel of ["luna.ps1", "src/Luna.psm1", "luna/luna-tools.lock.json", "downloads/luna-tools.zip", "docs/luna-sdk.md", "vendor/lunar-sdk/a.txt", "sdk/a.txt", "src/Luna/SessionBuilder/a.ps1", "tests/luna/fake-sdk/a.mjs", "vendor/gpuaudio/a.txt"]) {
        t(`name: ${rel} is not the SDK`, false, has("sdk-name", rel));
    }
    t("name: an entry of a zip file with a neutral name", true, has("sdk-name", "a.zip", "PK\x03\x04\0\0luna-builder-sdk/a.txt\0"));
    t("name: a binary file without such an entry", false, has("sdk-name", "a.zip", "PK\x03\x04\0\0luna-tools/a.txt\0"));

    const manifest = (fields) => has("sdk-package", "x/package.json", JSON.stringify(fields, null, 2));
    t("package: its name", true, manifest({ name: "@x/luna-builder-sdk" }));
    t("package: its author", true, manifest({ name: "x", author: { name: `${vendor}, Inc.` } }));
    for (const license of ["UNLICENSED", "SEE LICENSE IN terms.txt", "Proprietary", "Commercial"]) t(`package: licence ${license}`, true, manifest({ name: "x", license }));
    t("package: an open one that uses the SDK", false, manifest({ name: "luna-tools", license: "MIT", description: "talks to the LUNA Builder SDK", dependencies: { "luna-builder-sdk": "*" } }));
    t("package: only a licence is read as one", false, manifest({ name: "proprietary-format-reader", license: "MIT" }));
    t("package: the same words in another JSON file", false, has("sdk-package", "x/config.json", '{ "name": "luna-builder-sdk" }'));

    const notices = [
        `Copyright (c) 2019-2026 ${vendor}, Inc.`, `© 2026 - present, ${vendor}`, `Copyright by ${vendor}`, `Copyright: (2019–26). ${vendor}`, `SPDX-FileCopyrightText: 2026 ${vendor}`,
        `"copyright": "The ${vendor} Company"`, `/*\n * Copyright 2026\n * ${vendor}, Inc.\n */`, `// Copyright 2026\n// ${vendor.replace(" ", "\n// ")}`, `# Copyright 2026\n# ${vendor}`,
        `<p>&copy; 2026&nbsp;<a href="https://x.example">${vendor}</a></p>`, `<!-- &#169; ${vendor} -->`, `&#xA9; ${vendor}`,
        `&copy; <span>${vendor.replace(" ", "</span> <span>")}</span>`, `Copyright 2026 ${vendor.replace(" ", "&nbsp;")}`, `Copyright 2026 — ${vendor}`, `Copyright 2026 · ${vendor}`, `Copyright | ${vendor}`,
        `/* ${vendor}, Inc. All rights reserved. */`, ` * ${vendor}, Inc.\n * All rights reserved.`, `LUNA is a trademark. ${vendor}, Inc. All rights reserved.`,
    ];
    for (const n of notices) t(`notice: ${JSON.stringify(n.replace(vendor, "<vendor>"))}`, true, has("sdk-notice", "src/a.txt", `a\n${n}\n`));
    for (const at of [3, 4]) t(`notice: UTF-16 at byte ${at} of a binary file`, true, has("sdk-notice", "a.bin", Buffer.concat([Buffer.alloc(at, 1), Buffer.from(notices[0], "utf16le")])));
    t("notice: a trademark line", false, has("sdk-notice", "README.md", `LUNA is a trademark of ${vendor}, Inc. All rights reserved.\n`));
    const began = Date.now();
    has("sdk-notice", "a.raw", Buffer.concat([Buffer.alloc(1), Buffer.alloc(150000, 0xa9)]));
    t("notice: a long run of one byte does not hold the check up", false, Date.now() - began > 5000);
    t("notice: a document about the SDK breaks no rule", false, inspectFile({ rel: "docs/LUNA.md", buf: Buffer.from(doc) }).length);
    t("notice: of somebody else", false, has("sdk-notice", "LICENSE", "Copyright (c) 2026 Synchain\n"));

    const repo = tempRepo();
    const copy = makeTempDir("harness-selftest-sdk-");
    const linked = makeTempDir("harness-selftest-sdk-");
    const put = (rel, data) => {
        fs.mkdirSync(path.dirname(path.join(copy, rel)), { recursive: true });
        fs.writeFileSync(path.join(copy, rel), data);
    };
    const lines = (word, n) => Array.from({ length: n }, (_, i) => `the ${word} sentence number ${i} of a page nobody else has written`);
    const short = Array.from({ length: 40 }, (_, i) => `v${i}`).join("\n");
    const rulers = Array.from({ length: 6 }, (_, i) => `// ${"-".repeat(60)} part ${i}`).join("\n");
    const code = Array.from({ length: 8 }, (_, i) => `const part${i} = makeSomething(${i});\n}`);
    const binary = Buffer.from(Array.from({ length: 200 }, (_, i) => i % 7));
    const mit = fs.readFileSync(path.join(ROOT, "LICENSE"), "utf8");
    const env = { ...repo.env };
    for (const k of ["HARNESS_LUNA_SDK", "GITHUB_ACTIONS", "CI"]) delete env[k];
    const cli = (args, more = {}) => {
        const r = spawnSync(process.execPath, [fileURLToPath(import.meta.url), ...args], { cwd: ROOT, env: { ...env, ...more }, encoding: "utf8" });
        return { code: r.status, out: `${r.stdout}${r.stderr}` };
    };
    const commit = (message, files = {}) => {
        for (const [rel, data] of Object.entries(files)) repo.write(rel, data);
        repo.git(["add", "-A"]);
        repo.git(["commit", "-q", "-m", message]);
        return repo.git(["rev-parse", "HEAD"]).trim();
    };
    try {
        put("page-name-of-the-copy.txt", lines("first", 8).join("\n"));
        put("in/short.txt", short);
        put("in/rulers.txt", rulers);
        put("in/code.txt", code.join("\n"));
        put("in/bundle.txt", "word ".repeat(100) + "end");
        put("in/b.bin", binary);
        put("in/tiny.txt", "22\n");
        put("in/notices.txt", `Copyright (c) 2020 Somebody\n${mit}`);
        put("none/node_modules/x/a.txt", lines("package", 8).join("\n"));
        put("none/.git/config", "x\n");
        put("packed/a.zip", Buffer.concat([Buffer.from("PK\x03\x04"), binary, binary]));
        put("packed/b.txt", lines("packed", SHARED - 1).join("\n"));
        put("enough/a.txt", lines("enough", SHARED).join("\n"));
        const load = (dir) => {
            try {
                return loadSdk(dir);
            } catch {
                return null;
            }
        };
        const sdk = loadSdk(copy);
        const same = (content, by = sdk) => has("sdk-copy", "src/new.txt", content, by);
        const header = "// SPDX-License-Identifier: MIT\n";
        t("copy: a text file under another name", true, same(short));
        t("copy: with other line ends", true, same(short.replace(/\n/g, "\r\n")));
        t("copy: a binary file", true, same(binary));
        t("copy: code of short lines with a header on top", true, same(header + code.join("\n\n")));
        t("copy: seven lines of code are chance", false, same(header + code.slice(1).join("\n")));
        t("copy: a bundle of one line with a header on top", true, same(`${header}${"word ".repeat(100)}end`));
        t("copy: five long lines inside other text", true, same(lines("first", 5).join("\nown\n")));
        t("copy: four long lines are chance", false, same(lines("first", 4).join("\n")));
        t("copy: very short lines are the same anywhere", false, same(`own\n${short}`));
        t("copy: lines without words are the same anywhere", false, same(`own\n${rulers}`));
        t("copy: a short file is the same anywhere", false, same("22\n"));
        t("copy: the MIT text of a package", false, same(`own\nCopyright (c) 2020 Somebody\n${mit}`));
        t("copy: an open-source package next to it", false, same(lines("package", 8).join("\n")));
        t("copy: a folder with nothing to compare is no local copy", true, load(path.join(copy, "none")) === null);
        t("copy: neither is one with an archive nobody unpacked", true, load(path.join(copy, "packed")) === null);
        t("copy: a few long lines are enough to compare with", false, load(path.join(copy, "enough")) === null);
        // Two links, one of them a loop; a junction needs no rights on Windows, elsewhere the type is ignored
        fs.symlinkSync(copy, path.join(linked, "all"), "junction");
        fs.symlinkSync(linked, path.join(linked, "loop"), "junction");
        t("copy: what is behind a link is compared, a loop ends", true, same(short, load(linked)));
        t("copy: without a local copy the signs do not see it", false, has("sdk-copy", "src/new.txt", short));

        const base = commit("base", { "docs/LUNA.md": doc, "src/Luna.psm1": "x\n" });
        const root = ["--root", repo.dir];
        t("command line: a clean tree", false, cli(root).code !== 0);
        t("command line: without a local copy it says so", false, !/no local copy/.test(cli(root).out));
        const added = commit("add", { "vendor/luna-builder-sdk/a.txt": "x\n" });
        const red = cli(root);
        t("command line: a tracked folder", true, red.code === 1 && /vendor\/luna-builder-sdk\/a\.txt \[sdk-name\]/.test(red.out));
        repo.git(["rm", "-q", "-r", "vendor"]);
        const gone = commit("remove");
        t("command line: the folder is gone again", false, cli(root).code !== 0);
        t("commits: a folder a later commit deletes", true, cli([...root, "--commits", `${base}..${gone}`]).code === 1);
        t("commits: only the range counts", false, cli([...root, "--commits", `${added}..${gone}`]).code !== 0);
        repo.git(["checkout", "-q", "--orphan", "fresh"]);
        t("commits: a commit without a parent", true, scanSdkCommits([commit("orphan", { "luna-sdk/a.txt": "x\n" })], repo.dir).length === 1);
        repo.git(["checkout", "-q", "-B", "side", base]);
        commit("side", { "s.txt": "x\n" });
        repo.git(["checkout", "-q", "-B", "main", gone]);
        repo.git(["merge", "-q", "--no-ff", "--no-commit", "side"]);
        const merged = commit("merge", { "luna-sdk/m.txt": "x\n" });
        t("commits: a folder only the merge commit adds", true, scanSdkCommits([`${gone}..${merged}`], repo.dir).length === 1);
        repo.git(["reset", "-q", "--hard", gone]);
        // Written into the index: a checkout on Windows has no symbolic links
        const index = (entry) => repo.git(["update-index", "--add", "--cacheinfo", entry]);
        index(`160000,${base},luna-sdk`);
        t("tree: a submodule", true, cli(root).out.includes("luna-sdk [sdk-name]"));
        repo.git(["commit", "-q", "-m", "submodule"]);
        t("commits: a submodule", true, cli([...root, "--commits", "HEAD~1..HEAD"]).out.includes("luna-sdk [sdk-name]"));
        repo.git(["reset", "-q", "--hard", gone]);

        commit("change", { "src/Luna.psm1": `${notices[0]}\n` });
        t("commits: a tracked file that gets a notice", true, scanSdkCommits(["HEAD~1..HEAD"], repo.dir).length === 1);
        const blob = repo.git(["rev-parse", "HEAD:src/Luna.psm1"]).trim();
        index(`120000,${repo.git(["rev-parse", "HEAD:docs/LUNA.md"]).trim()},docs/link`);
        repo.git(["commit", "-q", "-m", "link"]);
        index(`100644,${blob},docs/link`);
        repo.git(["commit", "-q", "-m", "a file in place of the link"]);
        t("commits: a link that becomes a file with a notice", true, scanSdkCommits(["HEAD~1..HEAD"], repo.dir).length === 1);
        fs.rmSync(path.join(repo.dir, "src", "Luna.psm1"));
        t("tree: a file that is only in the index", true, scanTree(repo.dir).some((f) => f.includes("src/Luna.psm1 [sdk-notice]")));
        fs.rmSync(path.join(repo.dir, ".git", "objects", blob.slice(0, 2), blob.slice(2)), { force: true });
        const lost = cli([...root, "--commits", "HEAD~1..HEAD"]);
        t("command line: a file git cannot read is no pass", true, lost.code === 1 && lost.out.includes("cat-file failed"));
        repo.git(["reset", "-q", "--hard", gone]);

        const copied = commit("copied", { "src/new.txt": short });
        const byEnv = cli(root, { HARNESS_LUNA_SDK: copy });
        t("command line: the local copy of the environment", true, byEnv.code === 1 && byEnv.out.includes("[sdk-copy]"));
        t("command line: nothing about the local copy is printed", false, /short\.txt|page-name/.test(byEnv.out) || byEnv.out.includes(path.basename(copy)));
        t("command line: a local copy that is not there", true, cli(root, { HARNESS_LUNA_SDK: `${copy}-gone` }).code === 1);
        repo.git(["config", "harness.lunaSdk", copy]);
        t("command line: the local copy of git config, over commits", true, cli([...root, "--commits", `${gone}..${copied}`]).code === 1);
        t("command line: a range that cannot be read", true, cli([...root, "--commits", "harness-no-such-revision"]).code === 1);
        for (const args of [["--bogus"], ["--root"], ["--commits"]]) t(`command line: usage ${args}`, true, cli(args).code === 64);
    } finally {
        repo.cleanup();
        cleanupTempDir(linked);
        cleanupTempDir(copy);
    }
    const ci = fs.readFileSync(path.join(ROOT, ".github", "workflows", "ci.yml"), "utf8");
    t("CI runs the check over the tree, pull requests and pushes", false, ciErrors(ci).length);
    t("CI without the check of pull requests", true, ciErrors(ci.replace('check-sdk.mjs --commits "$BASE_SHA', "")).length === 1);
    return caseResult(cases);
}

function main(argv) {
    if (argv[0] === "--self-test") return kit.reportSelfTest("check-sdk", selfTest());
    kit.assertNodeVersion();
    const rest = [...argv];
    const root = rest[0] === "--root" ? rest.splice(0, 2)[1] : ROOT;
    const commits = rest[0] === "--commits";
    if (!root || (commits ? rest.length < 2 : rest.length)) throw new UsageError("usage: check-sdk.mjs [--root <dir>] [--commits <rev-list args...>]");
    const sdk = localSdk(root);
    const found = commits ? scanSdkCommits(rest.slice(1), root, sdk) : scanTree(root, sdk);
    if (!found.length) {
        console.log(`check-sdk passed (${sdk ? "signs, and compared with the local copy of the SDK" : SIGNS_ONLY})`);
        return 0;
    }
    console.error(`check-sdk FAILED: ${found.length} finding(s)`);
    for (const f of found.slice(0, 20)) console.error(f);
    if (found.length > 20) console.error(`  ... and ${found.length - 20} more`);
    return 1;
}

kit.runCli("check-sdk", import.meta.url, main);
