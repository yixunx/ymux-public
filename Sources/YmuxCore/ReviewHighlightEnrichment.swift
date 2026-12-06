import Foundation

extension ReviewHighlight {
    /// Runs after highlight.js in the helper (#222). highlight.js's Java grammar marks
    /// keywords, declarations, annotations, strings and comments, so most Java code
    /// (types in fields, locals, parameters and generics; method calls; constants)
    /// was plain text. In code outside any token, and in parameter lists, this marks
    /// capitalized names as types, `name(` and `::name` as calls, and ALL_CAPS names
    /// as constants. Strings, comments and annotations are left as they are.
    static let enrichment = #"""
// ymux (#222): highlight.js's Java grammar marks keywords, declarations, strings and
// comments only, so most Java reads as plain text. In code outside any token
// (and in parameter lists) this marks type names, method calls and constants.
const ymuxEnrich = (() => {
  const skip = /^(?:if|for|while|switch|catch|synchronized|return|new|throw|super|this|assert|yield|case|else|do|try|instanceof)$/;
  const words = /&(?:[a-z]+|#x?[0-9a-f]+);|[A-Za-z_$][\w$]*/gi;
  const span = (c, t) => '<span class="' + c + '">' + t + '</span>';
  function text(t) {
    return t.replace(words, (w, at) => {
      if (w[0] === "&") return w;
      const after = t.slice(at + w.length), before = t.slice(0, at);
      if (/^[a-z_$]/.test(w) && !skip.test(w) && (/^\s*\(/.test(after) || /::\s*$/.test(before))) return span("hljs-title function_ invoke__", w);
      if (/^[A-Z][A-Z0-9_]*$/.test(w) && w.length > 1 && /[A-Z0-9]$/.test(w)) return span("hljs-variable constant_", w);
      if (/^[A-Z]/.test(w) && /[a-z]/.test(w)) return span("hljs-title class_", w);
      return w;
    });
  }
  return { java: html => {
    const parts = html.split(/(<span class="[^"]*">|<\/span>)/);
    const open = [];
    return parts.map(p => {
      if (p.startsWith("<span ")) { open.push(p.slice(13, -2)); return p; }
      if (p === "</span>") { open.pop(); return p; }
      return open.every(c => c === "hljs-params") ? text(p) : p;
    }).join("");
  }};
})();
"""#
}
