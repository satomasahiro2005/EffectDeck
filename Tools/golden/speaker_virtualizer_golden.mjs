// speaker_virtualizer_golden.mjs
// Speaker Virtualizer（2.23.0）のフィルタの設計を、上流の design-core.js そのものに作らせる。
//
//   root=$(bash Tools/golden/extract_pin.sh)
//   EFFETUNE_ROOT="$root" node Tools/golden/speaker_virtualizer_golden.mjs
//
// 書き出し先は Tests/Fixtures/Designers/speaker-virtualizer-golden.json。Swift 側は同じ設定を
// SpeakerVirtualizerDesign.design に通し、4 本の FIR と照合する（Tests/Unit/SpeakerVirtualizerDesignTests.swift）。
// 頭の応答は上流の hrir-data.generated.js をそのまま使う（アプリは同じ中身の JSON を読む）。
//
// FFT の回転因子だけは designers_b_golden.mjs と同じ理由で double にする（上流の fft.js は Float32Array）。
// それ以外は上流のコードをそのまま呼ぶ。数の並びは {"f32": base64} で包み、鍵は並べ替えて書く。

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.join(here, '..', '..');
const root = process.env.EFFETUNE_ROOT
    ? path.resolve(process.env.EFFETUNE_ROOT)
    : path.join(repo, 'Vendor', 'effetune');
const outFile = path.join(repo, 'Tests', 'Fixtures', 'Designers', 'speaker-virtualizer-golden.json');

const load = relative => import(pathToFileURL(path.join(root, relative)).href);

const { default: FFT } = await load('js/utils/measurement-dsp/fft.js');
const core = await load('js/speaker-virtualizer/design-core.js');
const { HRIR_DATA } = await load('js/speaker-virtualizer/hrir-data.generated.js');
const upstreamVersion = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8')).version;

const doubleTwiddles = new Map();
function useDoubleTwiddles(fft) {
    if (fft.cosTable instanceof Float64Array) return;
    let table = doubleTwiddles.get(fft.size);
    if (!table) {
        const cos = new Float64Array(fft.size);
        const sin = new Float64Array(fft.size);
        for (let index = 0; index < fft.size; index += 1) {
            const angle = -2 * Math.PI * index / fft.size;
            cos[index] = Math.cos(angle);
            sin[index] = Math.sin(angle);
        }
        table = { cos, sin };
        doubleTwiddles.set(fft.size, table);
    }
    fft.cosTable = table.cos;
    fft.sinTable = table.sin;
}
for (const name of ['transform', 'realTransform']) {
    const original = FFT.prototype[name];
    FFT.prototype[name] = function patched(...args) {
        useDoubleTwiddles(this);
        return original.apply(this, args);
    };
}

function f32(values) {
    const array = Float32Array.from(values);
    return { f32: Buffer.from(array.buffer, array.byteOffset, array.byteLength).toString('base64') };
}

function sortKeys(value) {
    if (Array.isArray(value)) return value.map(sortKeys);
    if (value && typeof value === 'object') {
        return Object.fromEntries(Object.keys(value).sort().map(key => [key, sortKeys(value[key])]));
    }
    return value;
}

// 設定の鍵は上流の getParameters と同じ（hd / sa / hs / tc / rm / rd）。
const cases = [
    { name: 'defaults-48k', config: { sampleRate: 48000 } },
    { name: 'kemar-60-wide-flat-44k', config: { sampleRate: 44100, hd: 'kemar', sa: 60, hs: 120, tc: 0 } },
    { name: 'narrow-full-tone-96k', config: { sampleRate: 96000, hd: HRIR_DATA.heads.at(-1).id, sa: 20, hs: 80, tc: 100 } },
    { name: 'clamped-192k', config: { sampleRate: 192000, sa: 40, hs: 200, tc: -5, rm: 0, rd: 9000 } },
    { name: 'room-short-48k', config: { sampleRate: 48000, sa: 30, tc: 50, rm: 40, rd: 100 } },
    { name: 'room-44k', config: { sampleRate: 44100, hd: 'kemar', sa: 50, hs: 90, tc: 25, rm: 100, rd: 150 } },
];

const errors = [
    { name: 'rate', config: { sampleRate: 22050 } },
    { name: 'head', config: { sampleRate: 48000, hd: 'nobody' } },
    { name: 'angle', config: { sampleRate: 48000, sa: 35 } },
];

const out = {
    upstreamVersion,
    heads: HRIR_DATA.heads.map(head => head.id),
    angles: HRIR_DATA.angles,
    filterDelay: Object.fromEntries([44100, 48000, 88200, 96000, 176400, 192000].map(rate => [rate, (() => {
        return Math.round(160 * rate / 48000);
    })()])),
    cases: cases.map(({ name, config }) => {
        const result = core.designSpeakerVirtualizer(config, HRIR_DATA);
        const view = new DataView(result.payload);
        const channels = view.getUint32(4, true);
        const frames = view.getUint32(8, true);
        const floats = new Float32Array(result.payload, 32, channels * frames);
        return {
            name,
            input: config,
            config: result.config,
            taps: result.taps,
            sampleRate: view.getUint32(12, true),
            topology: view.getUint32(16, true),
            channels: Array.from({ length: channels }, (_, c) => f32(floats.subarray(c * frames, (c + 1) * frames)))
        };
    }),
    errors: errors.map(({ name, config }) => {
        try {
            core.designSpeakerVirtualizer(config, HRIR_DATA);
            return { name, input: config, code: null };
        } catch (error) {
            return { name, input: config, code: error.code };
        }
    })
};

fs.writeFileSync(outFile, JSON.stringify(sortKeys(out), null, 1) + '\n');
console.log(`wrote ${path.relative(repo, outFile)} (${out.cases.length} designs, ${out.errors.length} errors, ${fs.statSync(outFile).size} bytes)`);
