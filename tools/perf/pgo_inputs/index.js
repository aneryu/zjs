// Index and query a small generated collection using ordinary JS objects.
class Index {
    constructor() { this.groups = new Map(); }
    insert({key, value, name}) {
        let group = this.groups.get(key);
        if (group === undefined) {
            group = {names: [], total: 0n};
            this.groups.set(key, group);
        }
        group.names.push(name);
        group.total += BigInt(value);
    }
    *entries() {
        for (const [key, group] of this.groups)
            yield [key, group.names.join("|"), Number(group.total)];
    }
}
function* rows(size) {
    for (let i = 0; i < size; i++) {
        const key = i % 17;
        yield {key, value: (i * 13 + 3) % 97, name: "r" + i};
    }
}
function summarize(index, matches) {
    const summary = [];
    for (const [key, names, value] of index.entries()) {
        if (matches(names)) summary.push({key, value});
    }
    return JSON.parse(JSON.stringify(summary)).reduce((n, row) => n + row.key + row.value, 0);
}
async function run() {
    const pages = [120, 180, 256, 192];
    let checksum = 0;
    for (const count of pages) {
        const index = new Index();
        for (const row of rows(count)) index.insert(row);
        const subtotal = summarize(index, text => /r[2-4][0-9]/.test(text));
        checksum += await Promise.resolve(subtotal);
    }
    print(checksum);
}
run();
