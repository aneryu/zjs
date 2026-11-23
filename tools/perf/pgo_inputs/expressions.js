// Compile small arithmetic rules and evaluate them against separate records.
function compileRule(source) {
    const tokens = source.match(/[a-z]+|\d+|[()+*-]/g) || [];
    let cursor = 0;
    function primary() {
        const token = tokens[cursor++];
        if (token === "(") {
            const inner = sum();
            if (tokens[cursor++] !== ")") throw new SyntaxError(source);
            return inner;
        }
        if (/^\d+$/.test(token)) {
            const value = Number(token);
            return () => value;
        }
        if (typeof token !== "string" || !/^[a-z]+$/.test(token)) throw new SyntaxError(source);
        return row => row[token];
    }
    function product() {
        let term = primary();
        while (tokens[cursor] === "*") {
            cursor++;
            const lhs = term, rhs = primary();
            term = row => lhs(row) * rhs(row);
        }
        return term;
    }
    function sum() {
        let expr = product();
        while (tokens[cursor] === "+" || tokens[cursor] === "-") {
            const op = tokens[cursor++], lhs = expr, rhs = product();
            expr = op === "+" ? row => lhs(row) + rhs(row) : row => lhs(row) - rhs(row);
        }
        return expr;
    }
    const expr = sum();
    if (cursor !== tokens.length) throw new SyntaxError(source);
    return expr;
}
const rules = [];
for (let k = 1; k <= 24; k++) rules.push(compileRule("(units + " + k + ") * price - credit"));
let result = 0;
for (let i = 0; i < 1500; i++) {
    const row = {units: i % 19, price: i % 37, credit: i % 7};
    for (const evaluate of rules) result += evaluate(row);
}
print(result);
