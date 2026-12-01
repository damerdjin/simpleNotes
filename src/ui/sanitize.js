/**
 * Escapes HTML special characters to prevent XSS when interpolating into innerHTML.
 * @param {unknown} value
 * @returns {string}
 */
export function escapeHtml(value) {
    return String(value ?? '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

/**
 * Safely serializes a JS string argument embedded inside a double-quoted HTML event attribute.
 * @param {unknown} value
 * @returns {string}
 */
export function escapeJsArg(value) {
    return escapeHtml(JSON.stringify(String(value ?? '')));
}
