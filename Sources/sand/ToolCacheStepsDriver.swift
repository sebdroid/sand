import Foundation

// The driver runs a cache's setup actions in the builder with the runner's own Node, as the runner starts a JavaScript
// action: every pre, then every main in order, then every post in reverse, each with its inputs in INPUT_<NAME> and
// fresh file-command files. It reads what to run from steps.json in the builder's copy of the share, the token from a
// file sand wrote over SSH standard input, and it prints one report line at the end. What a step asks to add exists only
// here and in files inside the builder, which goes with the builder: the script of the cache gets it from one of them.
//
// node <driver.js> <copy of the share> <work folder> <token file> <volume>
enum ToolCacheStepsDriver {
    static let fileName = "driver.js"
    static let inputName = "steps.json"
    static let folder = "steps"
    // In the work folder: the steps' PATH and env additions as shell lines, which the script reads before it runs.
    static let scriptEnvName = "script.env"

    static let source = #"""
'use strict';
const fs = typeof require === 'function' ? require('fs') : null;
const path = typeof require === 'function' ? require('path') : null;
const childProcess = typeof require === 'function' ? require('child_process') : null;

function isSandSet(name) {
  const upper = name.toUpperCase();
  return upper === 'CI' || upper === 'AGENT_TOOLSDIRECTORY' || ['INPUT_', 'GITHUB_', 'RUNNER_'].some((p) => upper.startsWith(p));
}

// A step's GITHUB_ENV as the runner applies it: NODE_OPTIONS is ignored, a name sand sets for every step keeps sand's
// value and is only recorded, and the rest reaches the later steps.
function readEnvFile(text, number, record, report, added) {
  for (const [name, value] of parseKeyValues(text)) {
    if (name === '') {
      continue;
    }
    if (name.toUpperCase() === 'NODE_OPTIONS') {
      report.nodeOptions.push(number);
      continue;
    }
    record.additions.env[name] = value;
    if (isSandSet(name)) {
      report.kept.push({ step: number, name: name });
    } else {
      added[name] = value;
    }
  }
}

function shellQuoted(value) {
  return "'" + String(value).split("'").join("'\\''") + "'";
}

// What the script sees of the steps: their kept GITHUB_ENV additions and their PATH entries in front, newest first, as
// the steps saw them. Each value is single-quoted, a name a shell cannot export is left out, and so is anything that
// holds a masked value, the token among them.
function scriptEnv(added, prepend, masker) {
  const lines = [];
  for (const name of Object.keys(added).sort()) {
    const value = added[name];
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name) || name.toUpperCase() === 'PATH' || value.includes('\0') || masker.holds(name) || masker.holds(value)) {
      continue;
    }
    lines.push('export ' + name + '=' + shellQuoted(value));
  }
  const paths = prepend.slice().reverse().filter((p) => !p.includes('\0') && !masker.holds(p));
  if (paths.length > 0) {
    lines.push('PATH=' + shellQuoted(paths.join(':')) + '"${PATH:+:$PATH}"', 'export PATH');
  }
  return lines.map((l) => l + '\n').join('');
}

// A step's record with the masks known once every step has run, so a value a later step masked is *** too, in names
// and values alike.
function maskRecord(record, masker) {
  const env = {};
  for (const [name, value] of Object.entries(record.additions.env)) {
    env[masker.apply(name)] = masker.holds(value) ? '***' : value;
  }
  const outputs = {};
  for (const [name, value] of Object.entries(record.outputs)) {
    outputs[masker.apply(name)] = masker.holds(value) ? '***' : value;
  }
  return Object.assign({}, record, {
    lastLine: masker.apply(record.lastLine),
    outputs: outputs,
    additions: { path: record.additions.path.map((p) => (masker.holds(p) ? '***' : p)), env: env },
  });
}

function inputName(name) {
  return 'INPUT_' + name.replace(/ /g, '_').toUpperCase();
}

// The runner's rules for GITHUB_ENV, GITHUB_OUTPUT and GITHUB_STATE: NAME=value, or NAME<<DELIMITER and the lines up
// to one that is exactly the delimiter, without the newline before it.
function parseKeyValues(text) {
  const pairs = [];
  let index = 0;
  function readLine() {
    if (index >= text.length) {
      return null;
    }
    const lf = text.indexOf('\n', index);
    if (lf < 0) {
      const rest = text.slice(index);
      index = text.length;
      return { line: rest, newline: false };
    }
    const line = text.slice(index, lf);
    index = lf + 1;
    return { line: line, newline: true };
  }
  let next = readLine();
  while (next !== null) {
    const line = next.line;
    if (line !== '') {
      const equals = line.indexOf('=');
      const heredoc = line.indexOf('<<');
      if (equals >= 0 && (heredoc < 0 || equals < heredoc)) {
        pairs.push([line.slice(0, equals), line.slice(equals + 1)]);
      } else if (heredoc >= 0 && (equals < 0 || heredoc < equals)) {
        const name = line.slice(0, heredoc);
        const delimiter = line.slice(heredoc + 2);
        if (name === '' || delimiter === '') {
          throw new Error("Invalid format '" + line + "'. Name must not be empty and delimiter must not be empty");
        }
        const start = index;
        let end = index;
        let value = readLine();
        while (value === null || value.line !== delimiter) {
          if (value === null) {
            throw new Error("Invalid value. Matching delimiter not found '" + delimiter + "'");
          }
          if (!value.newline) {
            throw new Error('Invalid value. EOF marker missing new line.');
          }
          end = index - 1;
          value = readLine();
        }
        pairs.push([name, end > start ? text.slice(start, end) : '']);
      } else {
        throw new Error("Invalid format '" + line + "'");
      }
    }
    next = readLine();
  }
  return pairs;
}

// GITHUB_PATH as the runner reads it: every line that is not empty, split at any line ending.
function parsePaths(text) {
  return text.split(/\r\n|\n|\r/).filter((line) => line !== '');
}

function makeMasker() {
  const masks = [];
  return {
    add(value) {
      if (value && !masks.includes(value)) {
        masks.push(value);
        masks.sort((a, b) => b.length - a.length);
      }
    },
    holds(text) {
      return masks.some((m) => String(text).includes(m));
    },
    apply(text) {
      let out = String(text);
      for (const m of masks) {
        out = out.split(m).join('***');
      }
      return out;
    },
  };
}

function unescapeData(text) {
  return text.replace(/%0D/g, '\r').replace(/%0A/g, '\n').replace(/%25/g, '%');
}

// Workflow commands on a step's output: ::add-mask:: masks from then on, ::error:: and ::warning:: go to the build log,
// ::stop-commands:: turns them off until its token, and ::set-env and ::add-path are ignored, as the runner does.
function readCommands(text, masker, note) {
  let stopToken = null;
  for (const line of text.split(/\r\n|\n/)) {
    if (stopToken !== null) {
      if (line === '::' + stopToken + '::') {
        stopToken = null;
      }
      continue;
    }
    if (!line.startsWith('::')) {
      continue;
    }
    const end = line.indexOf('::', 2);
    if (end < 0) {
      continue;
    }
    const name = line.slice(2, end).split(' ')[0];
    const message = line.slice(end + 2);
    if (name === 'add-mask') {
      masker.add(unescapeData(message).trim());
    } else if (name === 'stop-commands') {
      stopToken = message;
    } else if (name === 'error' || name === 'warning') {
      note(name, unescapeData(message));
    }
  }
}

// A condition as pre-if and post-if may hold it; sand checked on the Mac that it is one of these.
function holds(condition, failed) {
  switch (condition.replace(/\s+/g, '')) {
    case 'always()':
    case '!cancelled()':
      return true;
    case 'success()':
      return !failed;
    case 'failure()':
      return failed;
    default:
      return false;
  }
}

function lastLine(text) {
  const lines = String(text).split(/\r\n|\n/).map((l) => l.trim()).filter((l) => l !== '');
  return lines.length ? lines[lines.length - 1] : '';
}

// The token file goes as soon as it is read, so no action reads it from there; only inputs that default to the token
// get it, from memory.
function main(args, masker) {
  const input = args[0];
  const work = args[1];
  const tokenFile = args[2];
  const volume = args[3];
  let token = '';
  if (fs.existsSync(tokenFile)) {
    token = fs.readFileSync(tokenFile, 'utf8').trim();
    masker.add(token);
    try {
      fs.unlinkSync(tokenFile);
    } catch (e) {}
  }
  const config = JSON.parse(fs.readFileSync(path.join(input, 'steps', 'steps.json'), 'utf8'));
  const report = { steps: [], kept: [], nodeOptions: [], notes: [], candidates: [] };
  const log = path.join(work, 'steps.log');
  const temp = path.join(work, 'temp');
  const workspace = path.join(work, 'workspace', 'sand-tool-cache');
  const filesFolder = path.join(work, 'files');
  for (const folder of [temp, workspace, filesFolder, path.join(work, 'actions')]) {
    fs.mkdirSync(folder, { recursive: true, mode: 0o700 });
  }
  const eventFile = path.join(work, 'event.json');
  fs.writeFileSync(eventFile, '{}');
  const realVolume = fs.realpathSync(volume);
  for (const folder of [temp, workspace, path.dirname(workspace), filesFolder]) {
    const real = fs.realpathSync(folder);
    if (real === realVolume || real.startsWith(realVolume + '/')) {
      throw new Error(folder + ' is on the cache volume, where a job would find what a step writes there');
    }
  }
  const toolCache = path.join(volume, 'hostedtoolcache');
  const cacheEnv = {};
  for (const [name, value] of Object.entries(config.env)) {
    cacheEnv[name] = value.startsWith('${volume}') ? volume + value.slice('${volume}'.length) : value;
  }
  const base = {};
  for (const [name, value] of Object.entries(process.env)) {
    const upper = name.toUpperCase();
    if (!/^(INPUT_|STATE_|GITHUB_|RUNNER_|ACTIONS_)/.test(upper) && upper !== 'NODE_OPTIONS' && upper !== 'NODE_ICU_DATA' && upper !== 'CI') {
      base[name] = value;
    }
  }
  const basePath = base.PATH || '/usr/bin:/bin:/usr/sbin:/sbin';
  const added = {};
  const prepend = [];
  const states = {};
  const records = {};
  const nodeVersions = {};
  const actionDirs = {};
  for (const step of config.steps) {
    const folder = path.join(work, 'actions', String(step.number));
    fs.mkdirSync(folder, { recursive: true });
    const unpacked = childProcess.spawnSync('tar', ['-xzf', path.join(input, step.archive), '-C', folder, '--strip-components', '1'], { encoding: 'utf8' });
    if (unpacked.status !== 0) {
      throw new Error('step ' + step.number + ': ' + step.uses + ' could not be unpacked: ' + lastLine(unpacked.stderr || ''));
    }
    actionDirs[step.number] = path.join(folder, step.path);
    records[step.number] = { number: step.number, seconds: 0, result: 'skipped', lastLine: '', node: null, outputs: {}, additions: { path: [], env: {} }, maskedInputs: [] };
  }
  function nodeFor(step) {
    return path.join(input, 'steps', 'node', step.node, 'node');
  }
  let counter = 0;
  let failed = null;
  function run(step, stage) {
    counter += 1;
    const files = {};
    for (const [key, name] of [['GITHUB_ENV', 'env'], ['GITHUB_PATH', 'path'], ['GITHUB_OUTPUT', 'output'], ['GITHUB_STATE', 'state'], ['GITHUB_STEP_SUMMARY', 'summary']]) {
      files[key] = path.join(filesFolder, name + '_' + counter);
      fs.writeFileSync(files[key], '', { mode: 0o600 });
    }
    const env = Object.assign({}, base, cacheEnv, added);
    env.PATH = prepend.slice().reverse().concat([basePath]).join(':');
    for (const [name, value] of Object.entries(step.inputs)) {
      env[inputName(name)] = value;
    }
    for (const name of step.tokenInputs) {
      env[inputName(name)] = token;
    }
    if (stage === 'post') {
      for (const [name, value] of Object.entries(states[step.number] || {})) {
        env['STATE_' + name] = value;
      }
    }
    Object.assign(env, {
      RUNNER_TOOL_CACHE: toolCache,
      AGENT_TOOLSDIRECTORY: toolCache,
      RUNNER_TEMP: temp,
      RUNNER_OS: config.os,
      RUNNER_ARCH: 'ARM64',
      RUNNER_ENVIRONMENT: 'self-hosted',
      GITHUB_WORKSPACE: workspace,
      GITHUB_ACTION_PATH: actionDirs[step.number],
      GITHUB_ACTION_REPOSITORY: step.repository,
      GITHUB_ACTION_REF: step.ref,
      GITHUB_REPOSITORY: step.repository,
      GITHUB_SHA: '0'.repeat(40),
      GITHUB_REF: 'refs/heads/main',
      GITHUB_RUN_ID: '1',
      GITHUB_RUN_NUMBER: '1',
      GITHUB_JOB: 'sand-tool-cache',
      GITHUB_EVENT_NAME: 'workflow_dispatch',
      GITHUB_EVENT_PATH: eventFile,
      GITHUB_SERVER_URL: 'https://github.com',
      GITHUB_API_URL: 'https://api.github.com',
      GITHUB_ACTIONS: 'true',
      CI: 'true',
    }, files);
    const record = records[step.number];
    if (nodeVersions[step.node] === undefined) {
      const version = childProcess.spawnSync(nodeFor(step), ['--version'], { encoding: 'utf8' });
      nodeVersions[step.node] = version.status === 0 ? version.stdout.trim() : null;
    }
    record.node = nodeVersions[step.node];
    const started = Date.now();
    const result = childProcess.spawnSync(nodeFor(step), [path.join(actionDirs[step.number], step[stage])], {
      cwd: workspace,
      env: env,
      encoding: 'utf8',
      maxBuffer: 256 * 1024 * 1024,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    record.seconds += Math.round((Date.now() - started) / 1000);
    const stdout = result.stdout || '';
    const stderr = result.stderr || '';
    let lastNote = '';
    const note = (kind, text) => {
      lastNote = masker.apply(text);
      report.notes.push({ step: step.number, kind: kind, text: lastNote });
    };
    readCommands(stdout, masker, note);
    readCommands(stderr, masker, note);
    fs.appendFileSync(log, '== step ' + step.number + ' ' + step.uses + ' (' + stage + ')\n' + masker.apply(stdout) + masker.apply(stderr));
    record.lastLine = lastNote || lastLine(stdout) || lastLine(stderr);
    // A file command the runner cannot read fails the step, as it does in the runner.
    let unreadable = null;
    const readFile = (key, apply) => {
      try {
        apply(fs.readFileSync(files[key], 'utf8'));
      } catch (error) {
        unreadable = unreadable || key + ': ' + (error && error.message ? error.message : error);
      }
    };
    readFile('GITHUB_ENV', (text) => readEnvFile(text, step.number, record, report, added));
    readFile('GITHUB_PATH', (text) => {
      for (const line of parsePaths(text)) {
        record.additions.path.push(line);
        const at = prepend.indexOf(line);
        if (at >= 0) {
          prepend.splice(at, 1);
        }
        prepend.push(line);
      }
    });
    readFile('GITHUB_OUTPUT', (text) => {
      for (const [name, value] of parseKeyValues(text)) {
        record.outputs[name] = value;
      }
    });
    readFile('GITHUB_STATE', (text) => {
      for (const [name, value] of parseKeyValues(text)) {
        states[step.number] = states[step.number] || {};
        states[step.number][name] = value;
      }
    });
    const code = result.error ? result.error.message : result.status === null ? 'signal ' + result.signal : result.status;
    if (code !== 0 || unreadable !== null) {
      record.result = 'failure';
      if (failed === null) {
        const what = code !== 0 ? 'exited with ' + code + (record.lastLine ? ': ' + record.lastLine : '') : 'wrote a file command the runner cannot read: ' + unreadable;
        failed = 'step ' + step.number + ': ' + step.uses + ' (' + stage + ') ' + what;
      }
    } else if (record.result !== 'failure') {
      record.result = 'success';
    }
  }
  const ran = {};
  for (const step of config.steps) {
    if (step.pre && holds(step.preIf, failed !== null)) {
      run(step, 'pre');
    }
  }
  for (const step of config.steps) {
    if (failed === null) {
      ran[step.number] = true;
      run(step, 'main');
    }
  }
  for (const step of config.steps.slice().reverse()) {
    if (step.post && ran[step.number] && holds(step.postIf, failed !== null)) {
      run(step, 'post');
    }
  }
  fs.writeFileSync(path.join(work, '\#(scriptEnvName)'), scriptEnv(added, prepend, masker), { mode: 0o600 });
  report.kept = report.kept.map((k) => ({ step: k.step, name: masker.apply(k.name) }));
  report.notes = report.notes.map((n) => ({ step: n.step, kind: n.kind, text: masker.apply(n.text) }));
  let id = 0;
  const candidates = [];
  for (const step of config.steps) {
    const record = maskRecord(records[step.number], masker);
    for (const [name, inputValue] of Object.entries(step.inputs)) {
      if (masker.holds(inputValue)) {
        record.maskedInputs.push(name);
      }
    }
    for (const [name, value] of Object.entries(record.additions.env)) {
      if (value.startsWith('/')) {
        id += 1;
        report.candidates.push({ id: 'c' + id, step: step.number, kind: 'env', name: name, value: value });
        candidates.push('c' + id + ' ' + Buffer.from(value).toString('base64') + ' 0');
      }
    }
    for (const value of record.additions.path) {
      if (value.startsWith('/')) {
        id += 1;
        report.candidates.push({ id: 'c' + id, step: step.number, kind: 'path', value: value });
        candidates.push('c' + id + ' ' + Buffer.from(value).toString('base64') + ' 1');
      }
    }
    report.steps.push(record);
  }
  fs.writeFileSync(path.join(work, 'candidates'), candidates.map((l) => l + '\n').join(''));
  process.stdout.write('SAND_TCB stepsreport ' + Buffer.from(JSON.stringify(report)).toString('base64') + '\n');
  if (failed !== null) {
    process.stderr.write(masker.apply(failed) + '\n');
    return 1;
  }
  return 0;
}

if (typeof require === 'function' && require.main === module) {
  let status = 1;
  const masker = makeMasker();
  try {
    status = main(process.argv.slice(2), masker);
  } catch (error) {
    process.stderr.write(masker.apply(String(error && error.message ? error.message : error)) + '\n');
  } finally {
    try {
      fs.unlinkSync(process.argv[4]);
    } catch (e) {}
  }
  process.exitCode = status;
}
"""#
}
