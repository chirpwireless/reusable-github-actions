// Evaluates runs-on of the build job of build-go.yml as JavaScript. One difference: Actions compares strings without case.
const test = require('node:test');
const assert = require('node:assert');
const {readFileSync} = require('node:fs');

const workflow = readFileSync('.github/workflows/build-go.yml', 'utf8');
const [, expression] = workflow.match(/\n  build:\n(?: {4}#.*\n)* {4}runs-on: \$\{\{ (.*) \}\}\n/);

function machine(event_name, ref, name) {
    const github = {event_name, ref, event: {repository: {name}}};
    const contains = (list, value) => list.includes(value);
    return new Function('github', 'contains', 'fromJSON', `return ${expression}`)(github, contains, JSON.parse);
}

const OURS = {group: 'builder'};
const MAIN = 'refs/heads/main';

test('a merge into main of a listed repository takes a GitHub machine', () => {
    assert.strictEqual(machine('push', MAIN, 'rule-modeler-engine'), 'ubuntu-24.04');
});

test('everything else stays on our machines', () => {
    for (const [event, ref, repo] of [
        ['pull_request', 'refs/pull/1/merge', 'rule-modeler-engine'],
        ['pull_request', MAIN, 'rule-modeler-engine'],
        ['push', 'refs/heads/develop', 'rule-modeler-engine'],
        ['push', 'refs/heads/main-2', 'rule-modeler-engine'],
        ['push', 'refs/tags/main', 'rule-modeler-engine'],
        ['workflow_dispatch', MAIN, 'rule-modeler-engine'],
        ['push', MAIN, 'transport-service'],
        ['push', MAIN, 'rule-modeler'],
        ['push', MAIN, 'bff'],
        ['push', MAIN, 'subscription'],
        ['push', MAIN, undefined],
    ]) assert.deepStrictEqual(machine(event, ref, repo), OURS, `${event} ${ref} ${repo}`);
});

test('one repository is on the list: another one is added here on purpose', () => {
    assert.deepStrictEqual(JSON.parse(expression.match(/contains\(fromJSON\('(\[.*?\])'\)/)[1]), ['rule-modeler-engine']);
});
