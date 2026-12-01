import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

const workflow = await readFile(new URL('../.github/workflows/release.yml', import.meta.url), 'utf8');
const ciWorkflow = await readFile(new URL('../.github/workflows/ci.yml', import.meta.url), 'utf8');
const lines = workflow.split('\n');
const scripts = [];
for (let i = 0; i < lines.length; i++) {
  if (lines[i].trim() !== 'script: |') continue;
  const indent = lines[i].length - lines[i].trimStart().length + 2;
  const body = [];
  for (i++; i < lines.length; i++) {
    if (lines[i].trim() && lines[i].search(/\S/) < indent) {
      i--;
      break;
    }
    body.push(lines[i].slice(indent));
  }
  scripts.push(body.join('\n'));
}
assert.equal(scripts.length, 2);
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const compile = body => new AsyncFunction('github', 'context', 'core', 'require', 'process', body);
const validate = compile(scripts[0]);
const publish = compile(scripts[1]);
const validationCore = { setOutput() {} };
const context = { eventName: 'workflow_dispatch', ref: 'refs/heads/master', repo: { owner: 'example', repo: 'deskmote' }, sha: 'a'.repeat(40) };
const releaseManifest = (version, notes) => () => ({ readFile: async () => JSON.stringify({ version, notes }) });

function triggers(source) {
  return source.match(/^on:\n((?:[ ].*\n)+)/m)?.[1] ?? '';
}

test('standalone CI covers every master push including manifest-only changes', () => {
  const ci = triggers(ciWorkflow);
  assert.deepEqual([...ci.matchAll(/^  (\w+):/gm)].map((event) => event[1]),
    ['push', 'pull_request', 'workflow_dispatch', 'workflow_call']);
  assert.match(ci, /^  push:\n    branches: \[master\]\n  pull_request:/m);
});

test('Release runs for master changes to the release manifest and supports manual dispatch', () => {
  const release = triggers(workflow);
  assert.deepEqual([...release.matchAll(/^  (\w+):/gm)].map((event) => event[1]), ['push', 'workflow_dispatch']);
  assert.match(release, /^  push:\n    branches: \[master\]\n    paths: \[\.github\/release\.json\]\n  workflow_dispatch:/m);
});

test('version validation rejects malformed input before accessing GitHub', async () => {
  for (const version of ['v0', 'v01', 'v1.0.0', '1.0', '../1.0.0', '1.0.0\n', '1.0.0; echo bad']) {
    let called = false;
    const github = { request: async () => { called = true; } };
    await assert.rejects(validate(github, context, validationCore, null, { env: { RELEASE_VERSION: version } }));
    assert.equal(called, false);
  }
});

test('new version is accepted only when the tag lookup returns 404', async () => {
  for (const status of [404, 403, 500]) {
    const github = { request: async (route, request) => {
      assert.equal(route, 'GET /repos/{owner}/{repo}/git/ref/tags/{tag}');
      assert.equal(request.tag, 'v1');
      throw Object.assign(new Error('lookup'), { status });
    } };
    const action = validate(github, context, validationCore, releaseManifest('v1'), { env: { RELEASE_VERSION: 'v1' } });
    if (status === 404) await action;
    else await assert.rejects(action);
  }
  await assert.rejects(validate(
    { request: async () => ({}) }, context, validationCore, releaseManifest('v1'),
    { env: { RELEASE_VERSION: 'v1' } }), /already has a tag/);
});

function fixture({
  draft = true, corrupt = false, failUpload = false, notes, conflictingTag = false, moveAfterUpload = false,
  existingAsset, sourceSHA = context.sha, metadataTarget = sourceSHA, encodedLookupBroken = false,
  missingTag = false, existingPublished = false, resume = false, refChange, publishedTag,
  eventName = context.eventName, ciSamples = []
} = {}) {
  const names = ['DeskMote-v1.zip'];
  const files = new Map(names.map((name, i) => ['dist/' + name, Buffer.from('archive-' + i)]));
  const checksum = createHash('sha256').update(files.get('dist/' + names[0])).digest('hex');
  if (corrupt) files.set('dist/' + names[0], Buffer.from('changed'));
  const calls = [];
  let ciReads = 0;
  let ciWaits = 0;
  let tagExists = (existingAsset !== undefined || resume) && !missingTag;
  let tagMoved = conflictingTag;
  let summarized = false;
  let uploaded = 0;
  let release = existingAsset === undefined ? null : {
    id: 7, tag_name: 'v1', name: 'v1', target_commitish: metadataTarget,
    draft: !existingPublished, prerelease: true, html_url: 'https://example.test/release',
    assets: existingAsset === 'none' ? [] : [{
      id: 9, name: 'DeskMote-v1.zip',
      state: existingAsset === 'starter' ? 'starter' : 'uploaded',
      size: existingAsset === 'starter' ? 0 : 9,
      digest: existingAsset === 'starter' ? null : 'sha256:' + (existingAsset === 'invalid' ? '0'.repeat(64)
        : createHash('sha256').update(Buffer.from('archive-0')).digest('hex'))
    }]
  };
  const readTag = async () => {
    if (!tagExists && !tagMoved) throw Object.assign(new Error('missing'), { status: 404 });
    return { data: { object: { type: 'commit', sha: tagMoved || (moveAfterUpload && uploaded > 0) ? 'b'.repeat(40) : sourceSHA } } };
  };
  const recordReleaseMutation = (action, request) => {
    calls.push([action, request]);
    if (refChange?.during === action) {
      tagExists = refChange.state !== 'missing';
      tagMoved = refChange.state === 'moved';
    }
  };
  const github = { rest: { git: {
    getRef: async () => {
      if (encodedLookupBroken) throw Object.assign(new Error('encoded route missing'), { status: 404 });
      return readTag();
    },
    createRef: async request => {
      assert.equal(request.sha, sourceSHA);
      assert.equal(request.ref, 'refs/tags/v1');
      tagExists = true;
      return { data: { object: { type: 'commit', sha: context.sha } } };
    }
  }, repos: {
    listReleases: async () => ({ data: release ? [release] : [] }),
    createRelease: async request => {
      if (release) throw Object.assign(new Error('release already exists'), { status: 422 });
      recordReleaseMutation('create', request);
      release = { ...request, id: 7, assets: [], html_url: 'https://example.test/release' };
      return { data: release };
    },
    uploadReleaseAsset: async request => {
      calls.push(['upload', request]);
      uploaded++;
      if (failUpload && request.name === 'DeskMote-v1.zip') throw new Error('upload failed');
    },
    deleteReleaseAsset: async request => { calls.push(['delete-starter', request]); },
    updateRelease: async request => {
      recordReleaseMutation('publish', request);
      release.draft = request.draft;
      if (publishedTag) release.tag_name = publishedTag;
      return { data: release };
    }
  } } };
  github.rest.actions = { async listWorkflowRuns(request) {
    assert.deepEqual(request, { ...context.repo, workflow_id: 'ci.yml', branch: 'master',
      event: 'push', head_sha: sourceSHA, per_page: 100 });
    const runs = ciSamples[ciReads++];
    assert.ok(runs, 'Unexpected additional CI request');
    return { data: { workflow_runs: runs } };
  } };
  github.request = async (route, request) => {
    assert.equal(route, 'GET /repos/{owner}/{repo}/git/ref/tags/{tag}');
    assert.equal(request.tag, 'v1');
    return readTag();
  };
  github.paginate = async (method, request) => (await method(request)).data;
  const core = { summary: { addLink() {}, async write() { summarized = true; } } };
  const require = name => {
    if (name === 'node:crypto') return { createHash };
    if (name === 'node:timers/promises') return { setTimeout: async () => { ciWaits++; } };
    assert.equal(name, 'node:fs/promises');
    return { async readFile(path, encoding) {
      assert.ok(files.has(path));
      return encoding ? files.get(path).toString(encoding) : files.get(path);
    } };
  };
  const process = { env: {
    RELEASE_VERSION: 'v1', RELEASE_DRAFT: String(draft), RELEASE_PRERELEASE: 'true', RELEASE_NOTES: notes,
    RELEASE_SOURCE_SHA: sourceSHA, RELEASE_ZIP_SHA256: checksum, RELEASE_RESUME: String(resume)
  } };
  return { calls, hasTag: () => tagExists, summarized: () => summarized, ciWaits: () => ciWaits,
    run: () => publish(github, { ...context, eventName }, core, require, process) };
}

test('automatic publication waits for successful standalone master CI on the exact source SHA', async () => {
  const related = { head_sha: context.sha, head_branch: 'master', event: 'push', status: 'completed', conclusion: 'success' };
  const f = fixture({ eventName: 'push', draft: false, ciSamples: [
    [{ ...related, head_sha: 'b'.repeat(40) }, { ...related, event: 'pull_request' }],
    [{ ...related, status: 'in_progress', conclusion: null }],
    [related]
  ] });
  await f.run();
  assert.equal(f.ciWaits(), 2);
  assert.ok(f.hasTag());
  assert.deepEqual(f.calls.map(call => call[0]), ['create', 'upload', 'publish']);
});

test('a failed standalone CI run blocks automatic publication before any release mutations', async () => {
  const f = fixture({ eventName: 'push', ciSamples: [[
    { head_sha: context.sha, head_branch: 'master', event: 'push', status: 'completed', conclusion: 'failure' }
  ]] });
  await assert.rejects(f.run(), /Standalone CI.*failure/);
  assert.equal(f.hasTag(), false);
  assert.deepEqual(f.calls, []);
});

test('draft upload attaches only the verified application archive to the exact commit', async () => {
  const f = fixture();
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['create', 'upload']);
  assert.equal(f.calls[0][1].draft, true);
  assert.equal(f.calls[0][1].prerelease, true);
  assert.equal(f.calls[0][1].tag_name, 'v1');
  assert.equal(f.calls[0][1].name, 'v1');
  assert.equal(f.calls[0][1].target_commitish, context.sha);
  assert.deepEqual(f.calls.slice(1).map(call => call[1].name),
    ['DeskMote-v1.zip']);
  assert.deepEqual(f.calls[1][1].data, Buffer.from('archive-0'));
});

test('publication happens only after all uploads succeed', async () => {
  const f = fixture({ draft: false });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['create', 'upload', 'publish']);
  assert.equal(f.calls.at(-1)[1].draft, false);
  assert.equal(f.calls.at(-1)[1].target_commitish, context.sha);
});

test('checksum mismatch prevents release creation', async () => {
  const f = fixture({ corrupt: true });
  await assert.rejects(f.run(), /Checksum mismatch/);
  assert.deepEqual(f.calls, []);
});

test('failed asset upload keeps the release as a draft', async () => {
  const f = fixture({ draft: false, failUpload: true });
  await assert.rejects(f.run(), /upload failed/);
  assert.ok(f.calls.every(call => call[0] !== 'publish'));
});

function manifestFixture(request, ref = 'refs/heads/master') {
  const outputs = {};
  let checkedTag = null;
  const github = { request: async (route, { tag }) => {
    assert.equal(route, 'GET /repos/{owner}/{repo}/git/ref/tags/{tag}');
    checkedTag = 'tags/' + tag;
    throw Object.assign(new Error('not found'), { status: 404 });
  } };
  const core = { setOutput(key, value) { outputs[key] = value; } };
  const require = name => {
    assert.equal(name, 'node:fs/promises');
    return { async readFile(path, encoding) {
      assert.equal(path, '.github/release.json');
      assert.equal(encoding, 'utf8');
      return JSON.stringify(request);
    } };
  };
  return {
    outputs,
    tag: () => checkedTag,
    run: (eventName = 'workflow_dispatch', env = { RELEASE_VERSION: request.version, RELEASE_DRAFT: String(request.draft),
      RELEASE_PRERELEASE: String(request.prerelease) }) => validate(github, { ...context, eventName, ref }, core, require, { env })
  };
}

test('a master push uses the committed version and flags for an automatic release', async () => {
  const f = manifestFixture({ version: 'v1', draft: false, prerelease: true, notes: 'Release notes' });
  await f.run('push', { RELEASE_VERSION: 'v2', RELEASE_DRAFT: 'true', RELEASE_PRERELEASE: 'false' });
  assert.equal(f.tag(), 'tags/v1');
  assert.deepEqual(f.outputs, { version: 'v1', draft: 'false', prerelease: 'true', notes: 'Release notes' });
});

test('push release requests require explicit boolean flags and reject other branches', async () => {
  for (const flags of [{ draft: 'false', prerelease: false }, { draft: false }]) {
    const f = manifestFixture({ version: 'v1', ...flags });
    await assert.rejects(f.run('push'), /draft and prerelease must be booleans/);
    assert.equal(f.tag(), null);
  }
  const otherBranch = manifestFixture({ version: 'v1', draft: false, prerelease: false }, 'refs/heads/feature');
  await assert.rejects(otherBranch.run('push'), /Unsupported release event/);
  assert.equal(otherBranch.tag(), null);
});

test('invalid manifest recovery IDs fail during manual validation before tag lookup', async () => {
  for (const resume_run_id of [0, -1, 0.5, '123', Number.MAX_SAFE_INTEGER + 1]) {
    const f = manifestFixture({ version: 'v1', draft: false, prerelease: false, resume_run_id });
    await assert.rejects(f.run('workflow_dispatch'), /Invalid resume_run_id/);
    assert.equal(f.tag(), null);
    assert.deepEqual(f.outputs, {});
  }
});

test('manual dispatch carries its own flags and the committed version into the release jobs', async () => {
  const f = manifestFixture({ version: 'v1', draft: true, prerelease: false });
  await f.run('workflow_dispatch', { RELEASE_VERSION: 'v1', RELEASE_DRAFT: 'false', RELEASE_PRERELEASE: 'true' });
  assert.equal(f.tag(), 'tags/v1');
  assert.deepEqual(f.outputs, { version: 'v1', draft: 'false', prerelease: 'true' });
});

test('the committed request requires the exact dispatch version', async () => {
  for (const version of [undefined, 1, 'v1\n']) {
    const f = manifestFixture({ version, draft: false, prerelease: true });
    await assert.rejects(f.run('workflow_dispatch', { RELEASE_VERSION: 'v1' }), /match the committed release version/);
    assert.equal(f.tag(), null);
    assert.deepEqual(f.outputs, {});
  }
});

test('manual release requests outside master cannot publish', async () => {
  const f = manifestFixture({ version: 'v1', draft: false, prerelease: true }, 'refs/heads/feature');
  await assert.rejects(f.run(), /Unsupported release event/);
  assert.equal(f.tag(), null);
});

test('manual release inputs preserve draft and stable-release choices', async () => {
  const outputs = {};
  const github = { request: async () => {
    throw Object.assign(new Error('not found'), { status: 404 });
  } };
  await validate(github, context, { setOutput(key, value) { outputs[key] = value; } }, releaseManifest('v2', 'Fix window placement'),
    { env: { RELEASE_VERSION: 'v2', RELEASE_DRAFT: 'true', RELEASE_PRERELEASE: 'false' } });
  assert.deepEqual(outputs, { version: 'v2', draft: 'true', prerelease: 'false', notes: 'Fix window placement' });
});

test('manual release cannot select a version that the tagged checkout cannot reproduce', async () => {
  let lookedUp = false;
  const github = { request: async () => {
    lookedUp = true;
    throw Object.assign(new Error('not found'), { status: 404 });
  } };
  await assert.rejects(validate(github, context, validationCore, releaseManifest('v1'), {
    env: { RELEASE_VERSION: 'v2' }
  }), /match the committed release version/);
  assert.equal(lookedUp, false);
});

test('committed release notes reach the created release unchanged', async () => {
  const notes = '## Fixed\n\n- Keep `window` geometry.\n- Literal ${{ text }} and $(text).';
  const manifest = manifestFixture({ version: 'v1', draft: false, prerelease: false, notes });
  await manifest.run();
  assert.equal(manifest.outputs.notes, notes);
  const release = fixture({ notes: manifest.outputs.notes });
  await release.run();
  assert.ok(release.calls[0][1].body.startsWith(notes + '\n\n'));
  assert.ok(release.calls[0][1].body.includes('Apple Silicon'));
});

test('non-text release notes fail before any tag lookup or publication', async () => {
  for (const notes of [null, false, 42, ['change'], { change: 'fixed' }]) {
    const f = manifestFixture({ version: 'v1', draft: false, prerelease: false, notes });
    await assert.rejects(f.run(), /notes must be a string/);
    assert.equal(f.tag(), null);
    assert.deepEqual(f.outputs, {});
  }
});


test('a concurrently created tag for another commit blocks release creation', async () => {
  const f = fixture({ draft: false, conflictingTag: true });
  await assert.rejects(f.run(), /tag.*commit/i);
  assert.deepEqual(f.calls, []);
});

test('a tag moved during uploads keeps the release unpublished', async () => {
  const f = fixture({ draft: false, moveAfterUpload: true });
  await assert.rejects(f.run(), /tag.*commit/i);
  assert.ok(f.calls.some(call => call[0] === 'create'));
  assert.ok(f.calls.every(call => call[0] !== 'publish'));
});


test('retry after completed upload publishes the existing draft without another release or ZIP', async () => {
  const f = fixture({ draft: false, existingAsset: 'valid' });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['publish']);
  assert.equal(f.calls[0][1].release_id, 7);
});

test('publication never recreates a missing tag for an existing release', async () => {
  const f = fixture({ draft: false, existingAsset: 'invalid', missingTag: true });
  await assert.rejects(f.run(), /Existing release does not have its original tag/);
  assert.equal(f.hasTag(), false);
  assert.deepEqual(f.calls, []);
});

test('a published release cannot satisfy a request to keep the release as a draft', async () => {
  const f = fixture({ draft: true, existingAsset: 'valid', existingPublished: true });
  await assert.rejects(f.run(), /Existing release is already published/);
  assert.deepEqual(f.calls, []);
});

test('retry after interrupted upload attaches the missing ZIP to the existing draft', async () => {
  const f = fixture({ draft: false, existingAsset: 'none' });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['upload', 'publish']);
  assert.equal(f.calls[0][1].release_id, 7);
});

test('existing ZIP with a different digest blocks publication without replacement', async () => {
  const f = fixture({ draft: false, existingAsset: 'invalid' });
  await assert.rejects(f.run(), /asset.*match|checksum/i);
  assert.deepEqual(f.calls, []);
});

test('retry replaces a zero-length starter on a draft before publishing', async () => {
  const f = fixture({ draft: false, existingAsset: 'starter' });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['delete-starter', 'upload', 'publish']);
  assert.equal(f.calls[0][1].asset_id, 9);
});

test('the release workflow queues pending requests', () => {
  assert.match(workflow, /^concurrency:\n  group: release\n  cancel-in-progress: false\n  queue: max$/m);
});

test('publication is stopped when the workflow is cancelled', () => {
  assert.match(workflow, /^  publish:\n    if: >-\n      !cancelled\(\) &&/m);
});

test('publication uses the documented tag namespace path instead of an encoded slash', async () => {
  const f = fixture({ draft: false, encodedLookupBroken: true });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['create', 'upload', 'publish']);
});

test('resumed publication keeps the original tested source SHA instead of the workflow repair SHA', async () => {
  const f = fixture({ draft: false, existingAsset: 'valid', sourceSHA: 'c'.repeat(40), resume: true });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['publish']);
});

test('resume uses the verified tag even when release metadata names the default branch', async () => {
  const f = fixture({ draft: false, existingAsset: 'valid', sourceSHA: 'c'.repeat(40), metadataTarget: 'master', resume: true });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['publish']);
});

test('resume stops without creating a tag or release if the original tag disappeared after validation', async () => {
  const f = fixture({ draft: false, sourceSHA: 'c'.repeat(40), missingTag: true, resume: true });
  await assert.rejects(f.run(), /original tag/);
  assert.equal(f.hasTag(), false);
  assert.deepEqual(f.calls, []);
});

test('resume stops without creating a release if the original tag moved after validation', async () => {
  const f = fixture({ draft: false, sourceSHA: 'c'.repeat(40), conflictingTag: true, resume: true });
  await assert.rejects(f.run(), /tag points to a different commit/);
  assert.deepEqual(f.calls, []);
});

test('resume creates the expected draft and attaches the verified ZIP when the original tag exists', async () => {
  const sourceSHA = 'c'.repeat(40);
  const f = fixture({ draft: false, sourceSHA, resume: true });
  await f.run();
  assert.deepEqual(f.calls.map(call => call[0]), ['create', 'upload', 'publish']);
  assert.equal(f.calls[0][1].tag_name, 'v1');
  assert.equal(f.calls[0][1].name, 'v1');
  assert.equal(f.calls[0][1].target_commitish, sourceSHA);
  assert.equal(f.calls[1][1].name, 'DeskMote-v1.zip');
  assert.deepEqual(f.calls[1][1].data, Buffer.from('archive-0'));
  assert.equal(f.calls[2][1].target_commitish, sourceSHA);
});

test('resume stops after draft creation if the original tag disappeared or moved during the request', async () => {
  for (const [state, expected] of [['missing', { status: 404 }], ['moved', /different commit/]]) {
    const f = fixture({ draft: false, sourceSHA: 'c'.repeat(40), resume: true,
      refChange: { during: 'create', state } });
    await assert.rejects(f.run(), expected);
    assert.deepEqual(f.calls.map(call => call[0]), ['create']);
    assert.equal(f.summarized(), false);
  }
});

test('resume does not report success if the original tag disappeared or moved during publication', async () => {
  for (const [state, expected] of [['missing', { status: 404 }], ['moved', /different commit/]]) {
    const f = fixture({ draft: false, existingAsset: 'valid', sourceSHA: 'c'.repeat(40), resume: true,
      refChange: { during: 'publish', state } });
    await assert.rejects(f.run(), expected);
    assert.deepEqual(f.calls.map(call => call[0]), ['publish']);
    assert.equal(f.summarized(), false);
  }
});

test('resume does not report success if publication returns a different release tag', async () => {
  const f = fixture({ draft: false, existingAsset: 'valid', sourceSHA: 'c'.repeat(40), resume: true,
    publishedTag: 'v2' });
  await assert.rejects(f.run(), /unexpected release metadata/);
  assert.equal(f.summarized(), false);
});

function releaseJobs(validate, build, publish, uploadMinute = '20') {
  return [
    { name: 'validate', status: 'completed', conclusion: validate },
    { name: 'build / Build and test', status: 'completed', conclusion: build, steps: [{
      name: 'Upload DeskMote', status: 'completed', conclusion: 'success',
      started_at: `2026-11-17T12:${uploadMinute}:30Z`, completed_at: `2026-11-17T12:${uploadMinute}:35Z`
    }] },
    { name: 'publish', status: 'completed', conclusion: publish }
  ];
}

const artifactDigest = 'sha256:' + 'a'.repeat(64);
const verifiedArtifact = {
  id: 71, name: 'DeskMote', expired: false, created_at: '2026-11-17T12:20:32Z', digest: artifactDigest
};

function resumeFixture({
  buildConclusion = 'success', sourceVersion = 'v1', sourceBranch = 'master',
  sourcePath = '.github/workflows/release.yml', sourceTagSHA = 'c'.repeat(40), runStatus = 'completed',
  latestJobs = releaseJobs('success', buildConclusion, 'failure'), earlierAttempts = [],
  artifacts = [verifiedArtifact], sourceNotes, requestNotes, sourceEvent = 'push', sourceTitle,
  sourceDraft = false, sourcePrerelease = true
} = {}) {
  const outputs = {};
  const requestedAttempts = [];
  const request = { version: 'v1', draft: false, prerelease: true, resume_run_id: 123, notes: requestNotes };
  const github = { rest: { actions: {
    getWorkflowRun: async args => {
      assert.equal(args.run_id, 123);
      return { data: { id: 123, run_attempt: earlierAttempts.length + 1, head_sha: 'c'.repeat(40), head_branch: sourceBranch, event: sourceEvent,
        display_title: sourceTitle,
        path: sourcePath, status: runStatus, conclusion: 'failure', head_repository: { full_name: 'example/deskmote' } } };
    },
    listJobsForWorkflowRun: async args => {
      assert.equal(args.run_id, 123);
      assert.equal(args.filter, 'latest');
      return { data: { jobs: latestJobs } };
    },
    listJobsForWorkflowRunAttempt: async args => {
      assert.equal(args.run_id, 123);
      const jobs = earlierAttempts[args.attempt_number - 1];
      assert.ok(jobs);
      requestedAttempts.push(args.attempt_number);
      return { data: { jobs } };
    },
    listWorkflowRunArtifacts: async args => {
      assert.equal(args.run_id, 123);
      assert.equal(args.name, 'DeskMote');
      return { data: { artifacts } };
    }
  }, repos: {
    getContent: async args => {
      assert.equal(args.ref, 'c'.repeat(40));
      assert.equal(args.path, '.github/release.json');
      return { data: { encoding: 'base64', content: Buffer.from(JSON.stringify({
        version: sourceVersion, draft: sourceDraft, prerelease: sourcePrerelease, notes: sourceNotes
      })).toString('base64') } };
    }
  }, git: {
    getRef: async () => ({ data: { object: { type: 'commit', sha: sourceTagSHA } } })
  } } };
  github.request = async (route, args) => {
    assert.equal(route, 'GET /repos/{owner}/{repo}/git/ref/tags/{tag}');
    assert.equal(args.tag, 'v1');
    return { data: { object: { type: 'commit', sha: sourceTagSHA } } };
  };
  github.paginate = async (method, args) => {
    const { data } = await method(args);
    return data.jobs ?? data.artifacts;
  };
  const require = () => ({ readFile: async () => JSON.stringify(request) });
  return { outputs, requestedAttempts, run: () => validate(github, context,
    { setOutput(key, value) { outputs[key] = value; } }, require, {
      env: { RELEASE_VERSION: request.version, RELEASE_DRAFT: String(request.draft),
        RELEASE_PRERELEASE: String(request.prerelease) }
    }) };
}

test('manual recovery uses the committed run ID and validated historical artifact', async () => {
  const recovered = resumeFixture({ sourceNotes: 'Original verified notes' });
  await recovered.run();
  assert.deepEqual(recovered.outputs, {
    source_sha: 'c'.repeat(40), resume_artifact_id: '71', resume_artifact_digest: artifactDigest,
    version: 'v1', draft: 'false', prerelease: 'true', notes: 'Original verified notes'
  });
});

test('resume accepts the original release run only after its versioned build passed', async () => {
  const f = resumeFixture({ sourceNotes: 'Verified release notes' });
  await f.run();
  assert.equal(f.outputs.source_sha, 'c'.repeat(40));
  assert.equal(f.outputs.resume_artifact_id, '71');
  assert.equal(f.outputs.resume_artifact_digest, artifactDigest);
  assert.equal(f.outputs.version, 'v1');
  assert.equal(f.outputs.notes, 'Verified release notes');
});

test('resume verifies the inputs of a build dispatched manually', async () => {
  const f = resumeFixture({ sourceEvent: 'workflow_dispatch',
    sourceTitle: 'Manual release v1 (draft=false, prerelease=true)', sourceDraft: true, sourcePrerelease: false });
  await f.run();
  assert.equal(f.outputs.resume_artifact_id, '71');
  assert.equal(f.outputs.draft, 'false');
  assert.equal(f.outputs.prerelease, 'true');
});

test('resume accepts original notes and rejects changes to a prior release request', async () => {
  await resumeFixture({ sourceNotes: 'Original', requestNotes: 'Original' }).run();
  await assert.rejects(resumeFixture({ sourceNotes: 'Original', requestNotes: 'Revised' }).run(),
    /Resume notes must match the original release request/);
});

test('resume rejects a manual build whose inputs cannot be verified', async () => {
  for (const title of [undefined, 'Manual release v1 (draft=true, prerelease=true)',
    'Manual release v2 (draft=false, prerelease=true)']) {
    const f = resumeFixture({ sourceEvent: 'workflow_dispatch', sourceTitle: title });
    await assert.rejects(f.run(), /Resume request does not match the tested release request/);
    assert.equal(f.outputs.resume_artifact_id, undefined);
  }
});

test('resume finds the successful package after full reruns fail validation on the existing tag', async () => {
  const blocked = releaseJobs('failure', 'skipped', 'skipped');
  const f = resumeFixture({
    latestJobs: blocked,
    earlierAttempts: [releaseJobs('success', 'failure', 'skipped'), releaseJobs('success', 'success', 'failure'), blocked]
  });
  await f.run();
  assert.equal(f.outputs.source_sha, 'c'.repeat(40));
  assert.equal(f.outputs.resume_artifact_id, '71');
  assert.deepEqual(f.requestedAttempts, [3, 2]);
});

test('resume can use carried jobs from a failed-only rerun without querying earlier attempts', async () => {
  const f = resumeFixture({
    earlierAttempts: [releaseJobs('success', 'success', 'failure')]
  });
  await f.run();
  assert.equal(f.outputs.resume_artifact_id, '71');
  assert.deepEqual(f.requestedAttempts, []);
});

test('resume rejects build success and publication failure from separate attempts', async () => {
  const f = resumeFixture({
    latestJobs: releaseJobs('failure', 'skipped', 'skipped'),
    earlierAttempts: [releaseJobs('success', 'success', 'cancelled'), releaseJobs('success', 'failure', 'failure')]
  });
  await assert.rejects(f.run(), /successful versioned build and a failed publication/);
  assert.deepEqual(f.outputs, {});
});

test('resume accepts a release workflow path qualified by a ref', async () => {
  const f = resumeFixture({ sourcePath: '.github/workflows/release.yml@master' });
  await f.run();
  assert.equal(f.outputs.resume_artifact_id, '71');
});

test('resume selects the verified upload even when a newer build fails after uploading the same name', async () => {
  const f = resumeFixture({
    latestJobs: releaseJobs('success', 'failure', 'skipped', '45'),
    earlierAttempts: [releaseJobs('success', 'success', 'failure')],
    artifacts: [
      { ...verifiedArtifact, id: 98, created_at: '2026-11-17T12:45:32Z', digest: 'sha256:' + 'b'.repeat(64) },
      verifiedArtifact,
      { ...verifiedArtifact, id: 65, created_at: '2026-11-17T12:02:32Z' }
    ]
  });
  await f.run();
  assert.deepEqual(f.requestedAttempts, [1]);
  assert.equal(f.outputs.resume_artifact_id, '71');
  assert.equal(f.outputs.resume_artifact_digest, artifactDigest);
});

test('resume stops when the verified upload is absent, expired or ambiguous', async () => {
  for (const artifacts of [
    [],
    [{ ...verifiedArtifact, id: 98, created_at: '2026-11-17T12:45:32Z' }],
    [{ ...verifiedArtifact, expired: true }],
    [verifiedArtifact, { ...verifiedArtifact, id: 75 }]
  ]) {
    const f = resumeFixture({ artifacts });
    await assert.rejects(f.run(), /verified DeskMote artifact/);
    assert.deepEqual(f.outputs, {});
  }
});

test('resume requires a successful upload step with a valid interval', async () => {
  for (const step of [[], [{ conclusion: 'failure' }], [{ started_at: null }], [{ completed_at: '2026-11-17T12:20:29Z' }]]) {
    const latestJobs = releaseJobs('success', 'success', 'failure');
    latestJobs[1].steps = step.map(overrides => ({ ...latestJobs[1].steps[0], ...overrides }));
    const f = resumeFixture({ latestJobs });
    await assert.rejects(f.run(), /successful DeskMote upload/);
    assert.deepEqual(f.outputs, {});
  }
});

async function downloadFixture(t, wrongDigest = false) {
  const download = workflow.match(/^      - name: Download verified release artifact\n((?: {8}.*\n)+)/m);
  assert.ok(download);
  assert.match(download[1], /if: needs\.validate\.outputs\.resume_artifact_id != ''/);
  assert.match(download[1], /RELEASE_ARTIFACT_ID: \$\{\{ needs\.validate\.outputs\.resume_artifact_id \}\}/);
  assert.match(download[1], /RELEASE_ARTIFACT_DIGEST: \$\{\{ needs\.validate\.outputs\.resume_artifact_digest \}\}/);
  const script = download[1].split('        run: |\n')[1].replace(/^ {10}/gm, '');
  const directory = await mkdtemp(join(tmpdir(), 'deskmote-release-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const packageName = 'DeskMote-v1.zip';
  const packageContents = 'verified payload';
  await writeFile(join(directory, packageName), packageContents);
  const fixtureZip = join(directory, 'fixture.zip');
  const zip = spawnSync('zip', ['-q', fixtureZip, packageName], { cwd: directory, encoding: 'utf8' });
  assert.equal(zip.status, 0, zip.stderr);
  const digest = 'sha256:' + createHash('sha256').update(await readFile(fixtureZip)).digest('hex');
  const curl = [
    'curl() {',
    '  [[ "${@: -1}" == "https://api.example.test/repos/example/deskmote/actions/artifacts/71/zip" ]] || return 2',
    '  while [[ $# -gt 1 && "$1" != --output ]]; do shift; done',
    '  [[ "$1" == --output ]] || return 2',
    '  cp "$FIXTURE_ZIP" "$2"',
    '}'
  ].join('\n');
  const result = spawnSync('/bin/bash', ['-eo', 'pipefail', '-c', curl + '\n' + script], {
    cwd: directory, encoding: 'utf8', env: {
      PATH: process.env.PATH, GITHUB_TOKEN: 'example', GITHUB_API_URL: 'https://api.example.test',
      GITHUB_REPOSITORY: 'example/deskmote', RELEASE_ARTIFACT_ID: '71',
      RELEASE_ARTIFACT_DIGEST: wrongDigest === 'missing' ? '' : wrongDigest ? artifactDigest : digest,
      RUNNER_TEMP: directory, FIXTURE_ZIP: fixtureZip
    }
  });
  return { result, payload: () => readFile(join(directory, 'dist', packageName), 'utf8') };
}

test('resumed publication extracts the package from the exact REST artifact ID', async t => {
  const fixture = await downloadFixture(t);
  assert.equal(fixture.result.status, 0, fixture.result.stderr);
  assert.equal(await fixture.payload(), 'verified payload');
});

test('resumed publication rejects an archive whose digest differs from GitHub metadata', async t => {
  const fixture = await downloadFixture(t, true);
  assert.equal(fixture.result.status, 1);
  await assert.rejects(fixture.payload(), { code: 'ENOENT' });
});

test('resumed publication rejects a missing artifact digest', async t => {
  const fixture = await downloadFixture(t, 'missing');
  assert.equal(fixture.result.status, 1);
  assert.match(fixture.result.stderr, /digest is required/);
  await assert.rejects(fixture.payload(), { code: 'ENOENT' });
});

test('resume rejects failed builds, mismatched versions, moved tags and untrusted source runs', async () => {
  for (const options of [
    { buildConclusion: 'failure' }, { sourceVersion: 'v2' }, { sourceBranch: 'feature' },
    { sourcePath: '.github/workflows/other.yml' }, { sourcePath: '.github/workflows/release.yml.bak@master' },
    { sourceTagSHA: 'b'.repeat(40) },
    { runStatus: 'in_progress' }
  ]) {
    const f = resumeFixture(options);
    await assert.rejects(f.run());
    assert.deepEqual(f.outputs, {});
  }
});
