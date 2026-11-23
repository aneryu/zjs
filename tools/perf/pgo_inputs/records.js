// Decode independently generated binary records, then group and consume them.
function encode(count, little) {
    const view = new DataView(new ArrayBuffer(12 * count + 1), 1);
    for (let i = 0; i < count; i++) {
        view.setUint16(i * 12, i % 13, little);
        view.setInt32(i * 12 + 2, (i * 37) % 509 - 254, little);
        view.setFloat32(i * 12 + 6, i / 8, little);
    }
    return view;
}
function* decode(view, little) {
    for (let off = 0; off < view.byteLength; off += 12)
        yield {key: view.getUint16(off, little), delta: view.getInt32(off + 2, little),
               cost: view.getFloat32(off + 6, little)};
}
function* select(rows, divisor) {
    for (const row of rows)
        if (row.key % divisor) yield row;
}
function* chunk(rows, width) {
    let items = [];
    for (const row of rows) {
        items.push(row);
        if (items.length === width) { yield items; items = []; }
    }
    if (items.length) yield items;
}
function summarize(rows) {
    let checksum = 0;
    for (const batch of chunk(select(rows, 3), 7))
        for (const record of batch)
            checksum = ((checksum * 33) ^ (record.key + record.delta + record.cost * 8)) | 0;
    return checksum;
}
for (const little of [false, true]) print(summarize(decode(encode(777, little), little)));
