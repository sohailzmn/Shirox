'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const script = new vm.Script(fs.readFileSync(path.join(__dirname, '../Sources/PlayerScript.js'), 'utf8'));
const anime = 'https://aniworld.to/anime/stream/beispiel/staffel-1/episode-';
const series = 'https://serienstream.to/serie/test/staffel-2/episode-';

function element(props) {
    const styles = new Map(), attrs = new Map(), listeners = new Map();
    return Object.assign({
        isConnected: true, hidden: false, visibility: 'visible', opacity: 1,
        getClientRects() { return this.hidden ? [] : [{}]; },
        getBoundingClientRect() { return {width: 320, height: 180}; },
        getAttribute(key) { return attrs.get(key) ?? null; },
        hasAttribute(key) { return attrs.has(key); },
        setAttribute(key, value) { attrs.set(key, value); },
        removeAttribute(key) { attrs.delete(key); },
        closest() { return null; },
        addEventListener(type, cb) {
            if (!listeners.has(type)) listeners.set(type, new Set());
            listeners.get(type).add(cb);
        },
        removeEventListener(type, cb) { listeners.get(type)?.delete(cb); },
        emit(type, payload = {}) {
            for (const cb of listeners.get(type) || []) cb({type, target: this, isTrusted: false, ...payload});
        },
        style: {
            getPropertyValue(key) { return styles.get(key)?.value || ''; },
            getPropertyPriority(key) { return styles.get(key)?.priority || ''; },
            setProperty(key, value, priority) { styles.set(key, {value, priority}); }
        },
    }, props);
}
function video(props) {
    return element({
        duration: 1440, currentTime: 30, paused: false, ended: false, controls: false,
        audioTracks: [], textTracks: [], playbackRate: 1, muted: false, readyState: 4,
        pause() { this.paused = true; this.emit('pause'); },
        async play() { this.paused = false; this.emit('playing'); },
        ...props
    });
}
function frame({url = anime + 1, child = false, videos = [], anchors = [], frames = [], viewport} = {}) {
    let now = 0, mutation, pending;
    const posts = [], relays = [], css = [];
    const context = element({
        URL, location: new URL(url), visualViewport: viewport,
        parent: {postMessage: msg => relays.push(structuredClone(msg))},
        document: {
            title: 'Beispiel', body: element(), documentElement: element(),
            createElement: () => element(),
            head: {appendChild: el => css.push(el.textContent)},
            querySelector() { return null; },
            querySelectorAll(selector) { return selector === 'video' ? videos : selector === 'iframe' ? frames : anchors; }
        },
        webkit: {messageHandlers: {orbit: {postMessage: obj => posts.push(structuredClone(obj))}}},
        getComputedStyle: el => el,
        MutationObserver: class { constructor(cb) { mutation = cb; } observe() {} },
        performance: {now: () => now}, setTimeout(cb) { pending = cb; return 1; }
    });
    context.window = context;
    context.top = child ? {} : context;
    script.runInNewContext(context);
    return {
        posts, controls: context.orbitPlayer, videos, anchors, relays, css,
        body: context.document.body, emit: context.emit.bind(context),
        updates: () => posts.filter(p => p.type === 'video'),
        fullscreen: () => posts.filter(p => p.type === 'fullscreen'),
        tick(ms) { now += ms; },
        mutate() { mutation([{type: 'attributes'}]); pending(); }
    };
}
test('only strict supported top domains and native-approved subframes participate', () => {
    for (const url of ['https://aniworld.to.example.org/', 'https://evil.aniworld.to/', 'http://s.to/serie/a',
        'https://user:pass@serienstream.to/', 'https://serienstream.cx:444/']) {
        assert.equal(frame({url}).controls, undefined);
    }
    const sample = video();
    const app = frame({child: true, url: 'https://example.test/embedded', videos: [sample]});
    assert.deepEqual(app.posts, [{type: 'ready'}]);
    assert.equal(sample.playsInline, undefined);
    assert.equal(app.controls.seek(100), false);
    assert.equal(app.controls.activate(), true);
    assert.equal(app.controls.activate(), true);
    assert.equal(app.updates().length, 1);
    assert.equal(sample.playsInline, true);
    assert.equal(app.updates()[0].title, '');
    assert.equal(app.posts.some(p => p.type === 'page'), false);
});
test('page links are visible, unique, scoped to this show, and stripped of arbitrary parameters', () => {
    const link = (href, props) => element({href, innerText: ' Folge   2 ', rel: 'next', ...props});
    const app = frame({url: series + 1, anchors: [
        link(series + '2?token=redacted#watch'), link(series + 2), link(series + 3, {hidden: true}),
        link(series + 4, {opacity: '0'}), link(series + 5, {visibility: 'hidden'}),
        link(series.replace('/test/', '/fremd/') + 2), link(series.replace('.to/', '.to.evil/') + 2),
        link(series.replace('test/', 'test/popup/') + 2), link('javascript:alert(1)'), link(anime + 2),
        link('https://www.s.to/serie/stream/test/staffel-3/episode-1?lang=de')
    ]});
    assert.deepEqual(app.posts[0].links.map(l => l.href), [series + 2, 'https://www.s.to/serie/stream/test/staffel-3/episode-1?lang=de']);
    assert.equal(app.posts[0].links[0].label, 'Folge 2');
    app.mutate();
    assert.equal(app.posts.length, 1);
    app.anchors.push(link(series + 6));
    app.mutate();
    assert.equal(app.posts.at(-1).links.length, 3);
    const unicode = 'https://www.aniworld.cc/anime/%C3%A4pfel/staffel-3/episode-';
    assert.equal(frame({url: unicode + 1, anchors: [link(unicode + 2)]}).posts[0].links.length, 1);
});
test('only an unambiguous visible MAL anime reference is reported on anime pages', () => {
    const ref = id => element({href: 'https://myanimelist.net/anime/' + id + '/Title'});
    const anchors = [ref(432), ref(432), {...ref(88), hidden: true}, element({href: 'https://myanimelist.net.example.org/anime/66'})];
    const app = frame({anchors});
    assert.equal(app.posts[0].malID, 432);
    assert.equal(frame({url: series + 1, anchors}).posts[0].malID, undefined);
    app.anchors.push(ref(187));
    app.mutate();
    assert.equal(app.posts.at(-1).malID, undefined);
});
test('German audio wins and a manual change survives later time updates', () => {
    const first = {language: 'en-US', enabled: true}, second = {language: 'deu', enabled: false};
    const sample = video({audioTracks: [first, second]});
    const app = frame({videos: [sample]});
    assert.equal(app.updates()[0].language, 'de');
    assert.equal(first.enabled, false);
    assert.equal(second.enabled, true);
    second.enabled = false; first.enabled = true;
    sample.emit('timeupdate');
    assert.equal(app.updates().length, 1);
    app.tick(1000);
    sample.emit('timeupdate');
    assert.equal(app.updates()[1].language, 'en');
    assert.equal(second.enabled, false);
});
test('English fallback selects German subtitles once and preserves an existing subtitle preference', () => {
    const captions = {kind: 'subtitles', language: 'de-DE', mode: 'disabled'};
    const sample = video({audioTracks: [{language: 'fr', enabled: true}, {label: 'English', enabled: false}],
        textTracks: [captions]});
    const app = frame({videos: [sample]});
    assert.equal(app.updates()[0].language, 'en');
    assert.equal(captions.mode, 'showing');
    captions.mode = 'disabled';
    app.controls.snapshot();
    assert.equal(captions.mode, 'disabled');
    const active = {kind: 'captions', language: 'fr', mode: 'showing'};
    frame({videos: [video({audioTracks: [{language: 'eng', enabled: true}], textTracks: [active, captions]})]});
    assert.equal(captions.mode, 'disabled');
});
test('only valid chapter cues create skip ranges, never dialogue or unbounded values', () => {
    const cue = (startTime, endTime, text) => ({startTime, endTime, text});
    const sample = video({textTracks: [
        {kind: 'subtitles', cues: [cue(0, 9, 'Opening')]},
        {kind: 'metadata', cues: [cue(1350, 1439, '{"type":"ending"}'), cue(0, NaN, 'Opening')]},
        {kind: 'chapters', mode: 'disabled', cues: [cue(0, 35, 'Rückblick'), cue(35, 125, 'Opening'),
            cue(35, 125, 'Opening'), cue(20, 2000, 'Intro'), cue(-1, 0, 'Abspann'), cue(200, 999, 'Ending')]}
    ]});
    const app = frame({videos: [sample]});
    assert.deepEqual(app.updates()[0].segments, [
        {kind: 'recap', start: 0, end: 35}, {kind: 'intro', start: 35, end: 125},
        {kind: 'outro', start: 1350, end: 1439}
    ]);
});
test('select only playing visible features and transfer controls on player replacement', () => {
    const sample = video({paused: true});
    const app = frame({videos: [video({duration: 15}), video({opacity: 0}), video({hidden: true}), video({duration: Infinity}), sample]});
    assert.equal(app.updates().length, 0);
    assert.equal(app.controls.toggle(), false);
    sample.play();
    assert.equal(app.controls.seek(90), true);
    assert.equal(sample.currentTime, 90);
    for (const invalid of [-1, NaN, Infinity, 1600, '95']) assert.equal(app.controls.seek(invalid), false);
    app.controls.toggle();
    assert.equal(app.updates().at(-1).playing, false);
    app.controls.toggle();
    assert.equal(app.updates().at(-1).playing, true);
    sample.isConnected = false;
    const next = video();
    app.videos.push(next);
    app.mutate();
    assert.equal(app.updates().at(-2).visible, false);
    assert.equal(app.controls.seek(125), true);
    assert.equal(next.currentTime, 125);
    assert.equal(sample.currentTime, 90);
    next.ended = true;
    next.emit('ended');
    assert.equal(app.updates().at(-1).ended, true);
    assert.equal(app.updates().at(-1).playing, false);
});
test('Orbit expansion hides native controls, unclamps the viewport, and restores inline styles', () => {
    const wrapper = element({position: 'static'});
    wrapper.style.setProperty('transform', 'translate(0,0)', 'important');
    const sample = video({controls: true, parentElement: wrapper});
    sample.style.setProperty('height', '20rem', 'important');
    const app = frame({videos: [sample]});
    wrapper.parentElement = app.body;
    assert.ok(sample.hasAttribute('data-orbit-inline'));
    assert.match(app.css[0], /media-controls-fullscreen-button/);
    assert.equal(app.controls.setExpanded(true), true);
    assert.equal(sample.style.getPropertyValue('height'), '100%');
    assert.equal(sample.controls, false);
    assert.equal(sample.style.getPropertyValue('position'), 'fixed');
    assert.equal(wrapper.style.getPropertyValue('transform'), 'none');
    assert.equal(app.body.style.getPropertyValue('overflow-y'), 'hidden');
    assert.equal(app.controls.setFit('invalid'), false);
    assert.equal(app.controls.setFit('cover'), true);
    assert.equal(sample.style.getPropertyValue('object-fit'), 'cover');
    app.controls.setExpanded(true);
    app.controls.setExpanded(false);
    assert.equal(sample.controls, true);
    assert.equal(sample.style.getPropertyValue('height'), '20rem');
    assert.equal(sample.style.getPropertyPriority('height'), 'important');
    assert.equal(app.body.style.getPropertyValue('overflow-y'), '');
    assert.equal(wrapper.style.getPropertyValue('transform'), 'translate(0,0)');
    assert.equal(wrapper.style.getPropertyPriority('transform'), 'important');
    app.controls.setExpanded(true);
    assert.equal(sample.style.getPropertyValue('object-fit'), 'contain');
    sample.ended = true;
    sample.emit('emptied');
    assert.equal(sample.hasAttribute('data-orbit-inline'), false);
    assert.equal(sample.controls, true);
    assert.deepEqual(app.fullscreen(), [{type: 'fullscreen', expanded: false}]);
});
test('Orbit resize follows the visible viewport and stops after exit', () => {
    const viewport = element({width: 390, height: 844, offsetTop: 1, offsetLeft: 2});
    const sample = video();
    const app = frame({videos: [sample], viewport});
    app.controls.setExpanded(true);
    assert.equal(sample.style.getPropertyValue('width'), '390px');
    Object.assign(viewport, {width: 844, height: 390, offsetTop: 10});
    viewport.emit('resize');
    assert.equal(sample.style.getPropertyValue('height'), '390px');
    assert.equal(sample.style.getPropertyValue('top'), '10px');
    app.controls.setExpanded(false);
    viewport.emit('resize');
    assert.equal(sample.style.getPropertyValue('width'), '');
});
test('only a trusted fullscreen gesture in the active player sends one request to Orbit', () => {
    const button = element({closest() { return this; }});
    button.setAttribute('aria-label', 'Vollbild');
    const sample = video({parentElement: element({contains: el => el === button})});
    const app = frame({videos: [sample]});
    let prevented = 0, stopped = 0;
    const gesture = {target: button, preventDefault() { prevented++; }, stopImmediatePropagation() { stopped++; }};
    app.emit('click', gesture);
    app.emit('click', {...gesture, isTrusted: true, target: element()});
    button.setAttribute('aria-label', 'Pause');
    app.emit('click', {...gesture, isTrusted: true});
    assert.equal(prevented, 0);
    button.setAttribute('aria-label', 'Enter full screen');
    app.emit('touchend', {...gesture, isTrusted: true});
    app.emit('click', {...gesture, isTrusted: true});
    assert.equal(prevented, 2);
    assert.equal(stopped, 2);
    assert.deepEqual(app.fullscreen(), [{type: 'fullscreen', expanded: true}]);
    app.controls.setExpanded(true);
    app.tick(500);
    app.emit('dblclick', {...gesture, isTrusted: true, target: sample});
    assert.deepEqual(app.fullscreen().at(-1), {type: 'fullscreen', expanded: false});
});
test('native Apple fullscreen is never requested, unexpected fullscreen exits once and requests Orbit', () => {
    let exits = 0, nativeStarts = 0;
    const sample = video({
        webkitExitFullscreen() { exits++; }, webkitEnterFullscreen() { nativeStarts++; }, requestFullscreen() { nativeStarts++; }
    });
    const app = frame({videos: [sample]});
    assert.equal(app.controls.enterFullscreen(), true);
    assert.equal(nativeStarts, 0);
    assert.deepEqual(app.fullscreen(), [{type: 'fullscreen', expanded: true}]);
    sample.webkitDisplayingFullscreen = true;
    sample.emit('webkitbeginfullscreen');
    assert.equal(exits, 0);
    sample.emit('webkitbeginfullscreen', {isTrusted: true});
    sample.emit('webkitpresentationmodechanged', {isTrusted: true});
    assert.equal(exits, 1);
    assert.equal(app.fullscreen().length, 2);
    assert.equal(nativeStarts, 0);
});
test('PiP stays visible, does not open fullscreen, and reports capability and exit', () => {
    const sample = video({
        webkitSetPresentationMode(mode) { this.webkitPresentationMode = mode; this.emit('webkitpresentationmodechanged', {isTrusted: true}); },
        webkitSupportsPresentationMode: mode => mode === 'picture-in-picture'
    });
    const app = frame({videos: [sample]});
    assert.equal(app.updates()[0].canPiP, true);
    sample.hidden = true;
    assert.equal(app.controls.togglePiP(), true);
    assert.equal(app.updates().at(-1).pip, true);
    assert.equal(app.updates().at(-1).visible, true);
    assert.equal(app.controls.enterFullscreen(), false);
    assert.equal(app.controls.setExpanded(true), false);
    assert.equal(app.controls.togglePiP(), true);
    assert.equal(app.updates().at(-1).pip, false);
    assert.equal(app.updates().at(-1).visible, false);
    assert.deepEqual(app.fullscreen(), []);
});
test('embedded players require a fresh single-use token for each level and restore parent frames on exit', () => {
    const token = 'orbit-test-001';
    const sample = video();
    const child = frame({child: true, url: 'https://player.test/', videos: [sample]});
    const inner = element({contentWindow: {}});
    const middle = frame({child: true, url: 'https://container.test/', frames: [inner]});
    const outer = element({contentWindow: {}});
    const top = frame({frames: [outer]});
    const from = (iframe, data) => ({isTrusted: true, origin: 'https://player.test', source: iframe.contentWindow, data});
    assert.equal(child.controls.armFullscreen(token), false);
    child.controls.activate();
    middle.controls.activate();
    assert.equal(child.controls.setExpanded(true, token), false);
    assert.equal(child.controls.armFullscreen('a'), false);
    assert.equal(child.controls.armFullscreen(token), true);
    child.tick(4000);
    assert.equal(child.controls.setExpanded(true, token), false);
    for (const tab of [child, middle, top]) assert.equal(tab.controls.armFullscreen(token), true);
    assert.equal(child.controls.setExpanded(true, 'different-token'), false);
    assert.equal(child.controls.setExpanded(true, token), true);
    assert.deepEqual(child.relays[0], {orbitFullscreen: 1, expanded: true, nonce: token});
    const event = from(inner, child.relays[0]);
    middle.emit('message', {...event, source: {}});
    middle.emit('message', {...event, isTrusted: false});
    middle.emit('message', {...event, origin: 'http://player.test'});
    middle.emit('message', {...event, data: {...event.data, nonce: 'wrong-token'}});
    inner.hidden = true;
    middle.emit('message', event);
    assert.equal(middle.relays.length, 0);
    inner.hidden = false;
    middle.emit('message', event);
    top.emit('message', from(outer, middle.relays[0]));
    assert.equal(inner.style.getPropertyValue('position'), 'fixed');
    assert.equal(outer.style.getPropertyValue('position'), 'fixed');
    assert.equal(top.relays.length, 0);
    child.controls.setExpanded(false);
    middle.emit('message', from(inner, child.relays[1]));
    top.emit('message', from(outer, middle.relays[1]));
    middle.emit('message', event);
    assert.equal(inner.style.getPropertyValue('position'), '');
    assert.equal(outer.style.getPropertyValue('position'), '');
    assert.equal(child.controls.setExpanded(true, token), false);
});
test('fullscreen speed, mute, subtitles and buffering reflect the live element', () => {
    const chapter = {kind: 'chapters', mode: 'hidden'};
    const en = {kind: 'captions', language: 'en', mode: 'disabled'};
    const de = {kind: 'subtitles', language: 'de', mode: 'disabled'};
    const sample = video({textTracks: [chapter, en, de]});
    const app = frame({videos: [sample]});
    const last = () => app.updates().at(-1);
    app.controls.setExpanded(true);
    assert.equal(last().canPiP, false);
    assert.equal(app.controls.togglePiP(), false);
    assert.equal(last().hasCaptions, true);
    assert.equal(last().captions, false);
    assert.equal(app.controls.setCaptions(true), true);
    assert.equal(last().captions, true);
    assert.equal(de.mode, 'showing');
    assert.equal(en.mode, 'disabled');
    assert.equal(app.controls.setCaptions(false), true);
    assert.equal(chapter.mode, 'hidden');
    assert.equal(last().captions, false);
    assert.equal(app.controls.setMuted(true), true);
    assert.equal(last().muted, true);
    assert.equal(app.controls.setMuted('false'), false);
    for (const rate of [0.5, 1.5, 2]) {
        assert.equal(app.controls.setRate(rate), true);
        assert.equal(last().rate, rate);
        assert.equal(sample.playbackRate, rate);
    }
    for (const rate of [0.49, 2.01, NaN, Infinity, '1']) assert.equal(app.controls.setRate(rate), false);
    sample.emit('waiting');
    assert.equal(last().buffering, true);
    sample.emit('canplay');
    assert.equal(last().buffering, false);
});
test('trailers and videos off an episode path never take over the player', () => {
    for (const app of [frame({videos: [video({duration: 179})]}), frame({url: 'https://aniworld.to/', videos: [video()]})]) {
        assert.equal(app.updates().length, 0);
        assert.equal(app.controls.enterFullscreen(), false);
        assert.equal(app.controls.setExpanded(true), false);
    }
});
