// Render short overlapping voices onto a shared stereo delay line.
class Delay {
    constructor(length, decay) {
        this.samples = new Float64Array(length);
        this.cursor = 0;
        this.decay = decay;
    }
    advance(input) {
        const echo = this.samples[this.cursor];
        this.samples[this.cursor] = input + echo * this.decay;
        if (++this.cursor === this.samples.length) this.cursor = 0;
        return input + echo;
    }
}
function oscillator(pitch, level) {
    let phase = 0;
    return () => {
        phase = (phase + pitch) & 255;
        return level * (Math.abs(phase - 128) - 64) / 64;
    };
}
function render(score, frames) {
    const left = new Delay(31, 0.25), right = new Delay(37, 0.375);
    const voices = [];
    let next = 0, checksum = 0;
    for (let i = 0; i < frames; i++) {
        while (next < score.length && score[next].start === i) {
            const note = score[next++];
            voices.push({end: i + note.length, sample: oscillator(note.pitch, note.level)});
        }
        let mixed = 0;
        for (let j = voices.length - 1; j >= 0; j--) {
            if (i < voices[j].end) mixed += voices[j].sample();
            else voices.splice(j, 1);
        }
        const l = left.advance(mixed), r = right.advance(mixed - l / 4);
        checksum = (Math.imul(checksum, 33) ^ Math.round((l + r) * 512)) | 0;
    }
    return checksum;
}
const score = Array.from({length: 108}, (_, i) => ({
    start: i * 31, length: 80 + i % 103, level: (i % 5 + 1) / 16, pitch: i % 47 + 1
}));
print(render(score, 3600));
