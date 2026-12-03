// The web client's file editor: CodeMirror 6. editor.js is an ES module; app.js imports it the first time
// a file is edited, and falls back to a plain textarea without it.
import { Compartment, EditorState } from "@codemirror/state";
import {
  EditorView, keymap, lineNumbers, highlightActiveLine, highlightActiveLineGutter, highlightSpecialChars, drawSelection,
} from "@codemirror/view";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import { searchKeymap, highlightSelectionMatches } from "@codemirror/search";
import { HighlightStyle, LanguageDescription, bracketMatching, indentOnInput, syntaxHighlighting } from "@codemirror/language";
import { languages } from "@codemirror/language-data";
import { tags as t } from "@lezer/highlight";

// Colours come from style.css, so the editor follows the page's light and dark themes.
const theme = EditorView.theme({
  "&": { color: "var(--fg)", backgroundColor: "var(--bg)", fontSize: "12px", minHeight: "60vh", borderTop: "0.5px solid var(--line)" },
  "&.cm-focused": { outline: "none" },
  ".cm-scroller": { fontFamily: "var(--font-mono)", lineHeight: "1.5" },
  ".cm-content": { caretColor: "var(--accent)" },
  ".cm-cursor, .cm-dropCursor": { borderLeftColor: "var(--accent)" },
  "&.cm-focused .cm-selectionBackground, .cm-selectionBackground, ::selection": {
    backgroundColor: "color-mix(in oklab, var(--accent) 30%, transparent)",
  },
  ".cm-gutters": { backgroundColor: "var(--bg)", color: "var(--fg-faint)", border: "none" },
  ".cm-activeLine, .cm-activeLineGutter": { backgroundColor: "var(--fill)" },
  ".cm-selectionMatch": { backgroundColor: "var(--fill-strong)" },
  ".cm-matchingBracket": { backgroundColor: "var(--fill-strong)", outline: "0.5px solid var(--line-strong)" },
  ".cm-searchMatch": { backgroundColor: "color-mix(in oklab, var(--mod) 30%, transparent)" },
  ".cm-searchMatch.cm-searchMatch-selected": { backgroundColor: "color-mix(in oklab, var(--mod) 55%, transparent)" },
  ".cm-panels": { backgroundColor: "var(--bg-2)", color: "var(--fg)" },
  ".cm-panels.cm-panels-top": { borderBottom: "0.5px solid var(--line)" },
  ".cm-panels.cm-panels-bottom": { borderTop: "0.5px solid var(--line)" },
  ".cm-panel.cm-search": { padding: "6px 8px", fontFamily: "var(--font-ui)", fontSize: "12px" },
  ".cm-panel .cm-textfield, .cm-panel .cm-button": {
    font: "inherit", color: "var(--fg)", backgroundColor: "var(--bg-3)", backgroundImage: "none",
    border: "0.5px solid var(--line-strong)", borderRadius: "6px", padding: "3px 8px",
  },
  ".cm-panel .cm-textfield:focus": { outline: "1px solid var(--accent)" },
  ".cm-panel .cm-button:active": { backgroundColor: "var(--bg-4)" },
  ".cm-panel label": { color: "var(--fg-muted)" },
  ".cm-panel button[name=close]": { color: "var(--fg-dim)" },
});

const highlight = HighlightStyle.define([
  { tag: [t.keyword, t.operatorKeyword, t.modifier, t.controlKeyword], color: "var(--accent)" },
  { tag: [t.string, t.special(t.string), t.regexp], color: "var(--add-text)" },
  { tag: [t.number, t.bool, t.null, t.atom], color: "var(--mod-text)" },
  { tag: [t.comment, t.meta], color: "var(--fg-faint)", fontStyle: "italic" },
  { tag: [t.typeName, t.className, t.namespace], color: "var(--mod)" },
  { tag: [t.function(t.variableName), t.function(t.propertyName), t.definition(t.variableName)], color: "var(--fg)", fontWeight: "600" },
  { tag: [t.propertyName, t.attributeName], color: "var(--fg-muted)" },
  { tag: [t.heading], fontWeight: "700" },
  { tag: [t.emphasis], fontStyle: "italic" },
  { tag: [t.strong], fontWeight: "700" },
  { tag: [t.link, t.url], color: "var(--accent)", textDecoration: "underline" },
  { tag: [t.invalid], color: "var(--del)" },
]);

// `onChange(text)` runs on every edit; `onSave()` on Cmd/Ctrl+S. The view outlives the DOM it sits in:
// re-append `dom` after a re-render to keep its undo history.
export function createEditor({ doc, path, label, onChange, onSave }) {
  const editable = new Compartment();
  const language = new Compartment();
  let destroyed = false;
  const view = new EditorView({
    state: EditorState.create({
      doc,
      extensions: [
        lineNumbers(), highlightActiveLineGutter(), highlightSpecialChars(), history(), drawSelection(),
        indentOnInput(), bracketMatching(), highlightActiveLine(), highlightSelectionMatches(),
        syntaxHighlighting(highlight), theme, language.of([]), editable.of([]),
        EditorView.contentAttributes.of({ "aria-label": label, spellcheck: "false", autocapitalize: "off", autocorrect: "off" }),
        keymap.of([{ key: "Mod-s", preventDefault: true, run: () => { onSave(); return true; } },
          ...defaultKeymap, ...historyKeymap, ...searchKeymap, indentWithTab]),
        EditorView.updateListener.of(update => { if (update.docChanged) onChange(update.state.doc.toString()); }),
      ],
    }),
  });
  // Grammars load on demand, one chunk each; the text shows plain until its grammar lands.
  const description = LanguageDescription.matchFilename(languages, path.split("/").pop() || path);
  if (description) {
    description.load().then(support => {
      if (!destroyed) view.dispatch({ effects: language.reconfigure(support) });
    }, () => {});
  }
  return {
    dom: view.dom,
    setReadOnly(readOnly) {
      view.dispatch({ effects: editable.reconfigure(readOnly ? [EditorState.readOnly.of(true), EditorView.editable.of(false)] : []) });
    },
    focus() { view.focus(); },
    destroy() { destroyed = true; view.destroy(); },
  };
}
