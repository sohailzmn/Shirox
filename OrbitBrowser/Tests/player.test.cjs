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
    return Object.assign(new EventTarget(), {
        isConnected: true, hidden: false, visibility: 'visible', opacity: 1,
        getClientRects() { return this.hidden ? [] : [{}]; },
        getBoundingClientRect() { return {width: 320, height: 180}; },
        getAttribute() { return ''; }, closest() { return null; },
        emit(type) { this.dispatchEvent(new Event(type)); }
    }, props);
}
function video(props) {
    const styles = new Map();
    return element({
        duration: 1440, currentTime: 30, paused: false, ended: false, controls: false,
        audioTracks: [], textTracks: [],
        pause() { this.paused = true; this.emit('pause'); },
        async play() { this.paused = false; this.emit('playing'); },
        style: {
            getPropertyValue(key) { return styles.get(key)?.value || ''; },
            getPropertyPriority(key) { return styles.get(key)?.priority || ''; },
            setProperty(key, value, priority) { styles.set(key, {value, priority}); }
        },
        ...props
    });
}
function frame({url = anime + 1, child = false, videos = [], anchors = []} = {}) {
    let now = 0, mutation, pending;
    const posts = [];
    const context = {
        URL, location: new URL(url),
        document: {
            title: 'Beispiel',
            querySelector() { return null; },
            querySelectorAll(selector) { return selector === 'video' ? videos : anchors; }
        },
        webkit: {messageHandlers: {orbit: {postMessage: obj => posts.push(structuredClone(obj))}}},
        getComputedStyle: el => el,
        MutationObserver: class { constructor(cb) { mutation = cb; } observe() {} },
        performance: {now: () => now}, setTimeout(cb) { pending = cb; return 1; },
        addEventListener() {}
    };
    context.window = context;
    context.top = child ? {} : context;
    script.runInNewContext(context);
    return {
        posts, controls: context.orbitPlayer, videos, anchors,
        updates: () => posts.filter(p => p.type === 'video'),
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
test('inline expansion restores styles and controls, PiP remains active while hidden', () => {
    const sample = video();
    sample.style.setProperty('height', '20rem', 'important');
    const app = frame({videos: [sample]});
    assert.equal(app.controls.setExpanded(true), true);
    assert.equal(sample.style.getPropertyValue('height'), '100%');
    assert.equal(sample.controls, true);
    app.controls.setExpanded(true);
    app.controls.setExpanded(false);
    assert.equal(sample.controls, false);
    assert.equal(sample.style.getPropertyValue('height'), '20rem');
    assert.equal(sample.style.getPropertyPriority('height'), 'important');
    assert.equal(app.controls.enterFullscreen(), false);
    sample.webkitEnterFullscreen = () => { sample.webkitDisplayingFullscreen = true; };
    assert.equal(app.controls.enterFullscreen(), true);
    sample.webkitDisplayingFullscreen = false;
    sample.hidden = true;
    sample.webkitPresentationMode = 'picture-in-picture';
    sample.emit('enterpictureinpicture');
    assert.equal(app.updates().at(-1).visible, true);
    sample.webkitPresentationMode = 'inline';
    sample.emit('leavepictureinpicture');
    assert.equal(app.updates().at(-1).visible, false);
});
