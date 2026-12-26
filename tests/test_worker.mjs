import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import test from 'node:test';

const source = await readFile(new URL('../worker.js', import.meta.url), 'utf8');
const {default: worker} = await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'));

test('default and explicit latest use main for every supported download path', async t => {
    const paths = new Map([
        ['/', 'install.sh'], ['/install', 'install.sh'], ['/install.sh', 'install.sh'],
        ['/un', 'uninstall.sh'], ['/uninstall', 'uninstall.sh'], ['/uninstall.sh', 'uninstall.sh']
    ]);
    for (const [path, file] of paths) {
        for (const suffix of ['', '?version=latest']) {
            const upstream = t.mock.method(globalThis, 'fetch', async url => {
                assert.equal(url, `https://raw.githubusercontent.com/goodpcb/sci/main/${file}`);
                return new Response('script contents');
            });
            const response = await worker.fetch(new Request(`https://sci.zdxq.xyz${path}${suffix}`));
            assert.equal(response.status, 200);
            assert.equal(response.headers.get('x-script-ref'), 'main');
            assert.equal(response.headers.get('cache-control'), 'no-store');
            assert.equal(await response.text(), 'script contents');
            upstream.mock.restore();
        }
    }
});

test('both version spellings select the fixed Git tag', async t => {
    for (const version of ['v5.2', '5.2', 'v5.3', '5.3', 'v5.3.1', '5.3.1', 'v5.3.2', '5.3.2']) {
        const ref = version.startsWith('v') ? version : 'v' + version;
        const upstream = t.mock.method(globalThis, 'fetch', async (url, options) => {
            assert.equal(url, `https://raw.githubusercontent.com/goodpcb/sci/${ref}/install.sh`);
            assert.equal(options.method, 'GET');
            assert.equal(options.signal.aborted, false);
            return new Response('fixed release');
        });
        const response = await worker.fetch(new Request(`https://sci.zdxq.xyz/?version=${version}`));
        assert.equal(response.status, 200);
        assert.equal(response.headers.get('x-script-ref'), ref);
        upstream.mock.restore();
    }
});

test('versioned uninstall HEAD has the selected ref and an empty body', async t => {
    t.mock.method(globalThis, 'fetch', async (url, options) => {
        assert.equal(url, 'https://raw.githubusercontent.com/goodpcb/sci/v5.2/uninstall.sh');
        assert.equal(options.method, 'HEAD');
        return new Response(null);
    });
    const response = await worker.fetch(new Request('https://sci.zdxq.xyz/uninstall?version=v5.2', {method: 'HEAD'}));
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('x-script-ref'), 'v5.2');
    assert.equal(await response.text(), '');
});

test('invalid, empty, and repeated versions are rejected before fetching', async t => {
    const upstream = t.mock.method(globalThis, 'fetch', async () => {
        throw new Error('Unexpected upstream request');
    });
    for (const query of ['version=', 'version=main', 'version=../main', 'version=v5.2/file', 'version=v5.2&version=latest']) {
        const response = await worker.fetch(new Request(`https://sci.zdxq.xyz/?${query}`));
        assert.equal(response.status, 400);
    }
    assert.equal(upstream.mock.callCount(), 0);
});

test('unsupported paths and methods never request a script', async t => {
    const upstream = t.mock.method(globalThis, 'fetch', async () => {
        throw new Error('Unexpected upstream request');
    });
    for (const path of ['/favicon.ico', '/__proto__', '/constructor']) {
        const response = await worker.fetch(new Request(`https://sci.zdxq.xyz${path}`));
        assert.equal(response.status, 404);
    }
    const response = await worker.fetch(new Request('https://sci.zdxq.xyz/', {method: 'POST'}));
    assert.equal(response.status, 405);
    assert.equal(response.headers.get('allow'), 'GET, HEAD');
    assert.equal(upstream.mock.callCount(), 0);
});

test('an unknown release retains the upstream error status', async t => {
    t.mock.method(globalThis, 'fetch', async () => new Response('Not found', {status: 404}));
    const response = await worker.fetch(new Request('https://sci.zdxq.xyz/?version=v99.99'));
    assert.equal(response.status, 404);
    assert.equal(response.headers.get('x-script-ref'), 'v99.99');
});

test('upstream failure returns 502', async t => {
    t.mock.method(console, 'error', () => {});
    t.mock.method(globalThis, 'fetch', async () => { throw new Error('Network unavailable'); });
    const response = await worker.fetch(new Request('https://sci.zdxq.xyz/'));
    assert.equal(response.status, 502);
    assert.equal(await response.text(), 'GitHub upstream unavailable; please retry later');
});
