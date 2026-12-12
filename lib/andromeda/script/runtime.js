// Runs one compiled MDX file and renders it to HTML, the way Astro's JSX
// renderer would. Loaded into mini_racer as is, and into a fresh Node `vm`
// context per file by node_host.js; it uses nothing but the language itself.
//
// Input (see Andromeda::Script::Document#input):
//   entry        id of the MDX module in `modules`
//   modules      id -> one of
//                  {kind: "code", code, imports: {specifier: id}}
//                  {kind: "json", value}
//                  {kind: "image", value}      (Astro's ImageMetadata shape)
//                  {kind: "component", names}  (export name -> component name)
//   frontmatter  the file's frontmatter; {"$$date": iso} becomes a Date
//   components   component tag names to supply for tags never imported
//   headings / code / images
//                what the host filled in for the compiler's markers
//                (slugs, highlighted HTML, resolved URLs), by index
//
// Output: {ok: true, segments} or {ok: false, error}. Segments are HTML
// strings and component calls, {component, props, children, slots}, whose
// children and slots are segments again: components are Rails partials,
// rendered by the host once the JS is done.
(function () {
  "use strict";

  // Neither mini_racer nor a bare `vm` context has a console, and Node's
  // stdout is the host's channel, so what content logs is discarded.
  if (typeof globalThis.console === "undefined") {
    const ignore = () => {};
    globalThis.console = { log: ignore, info: ignore, warn: ignore, error: ignore, debug: ignore };
  }

  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const Fragment = Symbol.for("andromeda:fragment");
  const VNODE = Symbol.for("andromeda:vnode");
  const COMPONENT = "$$component";
  const SLOT = "$$slot";
  const IMAGE = "$$andromeda_image";

  // Content set with `set:html`: output without escaping.
  class HTMLString {
    constructor(value) { this.value = String(value); }
    toString() { return this.value; }
  }

  // ---- JSX runtime (`andromeda/jsx-runtime`), after astro/jsx-runtime ----

  function markRawChildren(child) {
    if (typeof child === "string") return new HTMLString(child);
    if (Array.isArray(child)) return child.map(markRawChildren);
    return child;
  }

  function transformSetDirectives(props) {
    if ("set:html" in props) {
      props.children = markRawChildren(props["set:html"]);
      delete props["set:html"];
    } else if ("set:text" in props) {
      const value = props["set:text"];
      props.children = typeof value === "string" ? new HTMLString(escapeHTML(value)) : value;
      delete props["set:text"];
    }
  }

  function jsx(type, props, key) {
    props = props || {};
    if (key !== undefined) props.key = key;
    transformSetDirectives(props);
    return { [VNODE]: true, type, props };
  }

  const jsxRuntime = { Fragment, jsx, jsxs: jsx, jsxDEV: jsx };

  // ---- HTML output, after Astro's escape.js / render/util.js ----

  function escapeHTML(value) {
    return String(value).replace(/[&<>'"]/g, (c) =>
      c === "&" ? "&amp;" : c === "<" ? "&lt;" : c === ">" ? "&gt;" : c === "'" ? "&#39;" : "&quot;");
  }

  function toAttributeString(value) {
    return String(value).replace(/&/g, "&amp;").replace(/"/g, "&quot;");
  }

  // A dynamic tag name (`<Tag>`) is kept to what an element name may be, as
  // in Astro 7.4.4: otherwise "!--" or "p/onclick=..." would write markup.
  const ELEMENT_NAME = /^[a-zA-Z][\w\-.:\u00B7\u00C0-\u{EFFFF}]*/u;

  function sanitizeElementName(tag) {
    const name = ELEMENT_NAME.exec(tag)?.[0];
    if (name !== undefined && name.length === tag.length) return tag;
    const trimmed = ELEMENT_NAME.exec(tag.trim())?.[0];
    if (!trimmed) throw new Error(`Invalid element name: ${JSON.stringify(tag)}`);
    return trimmed;
  }

  const VOID_ELEMENTS = /^(area|base|br|col|command|embed|hr|img|input|keygen|link|meta|param|source|track|wbr)$/i;
  const BOOLEAN_ATTRIBUTES = /^(?:allowfullscreen|async|autofocus|autoplay|checked|controls|default|defer|disabled|disablepictureinpicture|disableremoteplayback|formnovalidate|inert|loop|muted|nomodule|novalidate|open|playsinline|readonly|required|reversed|scoped|seamless|selected|itemscope)$/i;
  const INVALID_ATTRIBUTE_NAME = /[\s"'>/=]/;

  function clsx(value) {
    if (typeof value === "string" || typeof value === "number") return value ? String(value) : "";
    if (Array.isArray(value)) return value.map(clsx).filter(Boolean).join(" ");
    if (value && typeof value === "object") return Object.keys(value).filter((k) => value[k]).join(" ");
    return "";
  }

  const kebab = (k) => (k.toLowerCase() === k ? k : k.replace(/[A-Z]/g, (m) => `-${m.toLowerCase()}`));

  function toStyleString(object) {
    let output = "";
    for (const key of Object.keys(object)) {
      const value = object[key];
      if (!((typeof value === "string" && value.trim()) || typeof value === "number")) continue;
      if (output) output += ";";
      output += key[0] !== "-" && key[1] !== "-" ? `${kebab(key)}:${value}` : `${key}:${value}`;
    }
    return output;
  }

  function addAttribute(value, key) {
    if (value == null || INVALID_ATTRIBUTE_NAME.test(key)) return "";
    if (key === "set:html" || key === "set:text") return "";
    if (key === "class:list") {
      const list = toAttributeString(clsx(value));
      return list === "" ? "" : ` class="${list}"`;
    }
    if (key === "style" && !(value instanceof HTMLString)) {
      if (Array.isArray(value) && value.length === 2) {
        return ` style="${toAttributeString(`${toStyleString(value[0])};${value[1]}`)}"`;
      }
      if (typeof value === "object") return ` style="${toAttributeString(toStyleString(value))}"`;
    }
    if (key === "className") return ` class="${toAttributeString(value)}"`;
    if (BOOLEAN_ATTRIBUTES.test(key) || ((key === "popover" || key === "download" || key === "hidden") && typeof value === "boolean")) {
      return value ? ` ${key}` : "";
    }
    if (value === "") return ` ${key}`;
    return ` ${key}="${toAttributeString(value)}"`;
  }

  // ---- Rendering, after Astro's renderJSX ----

  const isVNode = (value) => Boolean(value && typeof value === "object" && value[VNODE]);

  class Output {
    constructor() { this.segments = []; }
    html(text) {
      const last = this.segments.length - 1;
      if (last >= 0 && typeof this.segments[last] === "string") this.segments[last] += text;
      else this.segments.push(text);
    }
    component(call) { this.segments.push(call); }
  }

  async function renderNode(node, out, context) {
    if (node instanceof HTMLString) {
      if (node.value.trim() !== "") out.html(node.value);
      return;
    }
    if (typeof node === "string") return out.html(escapeHTML(node));
    if (typeof node === "function") return;
    if (!node && node !== 0) return;
    if (Array.isArray(node)) {
      for (const child of node) await renderNode(child, out, context);
      return;
    }
    if (isVNode(node)) return renderVNode(node, out, context);
    if (node && typeof node.then === "function") return renderNode(await node, out, context);
    out.html(escapeHTML(`${node}`));
  }

  async function renderVNode(vnode, out, context) {
    const { type, props } = vnode;
    if (type == null) {
      throw new Error("The content contains an undefined component. Did you forget to import it, or is there a typo?");
    }
    if (type === Fragment) return renderNode(props.children, out, context);
    if (type[COMPONENT]) return renderComponent(type[COMPONENT], props, out, context);
    if (typeof type === "string") return renderElement(type, props, out, context);
    if (typeof type === "function") return renderNode(await type(props), out, context);
    throw new Error(`Cannot render a component of type ${typeof type}`);
  }

  async function renderElement(tag, props, out, context) {
    tag = sanitizeElementName(tag);
    const { children, ...attributes } = props;
    if ("data-andromeda-code" in attributes) {
      return out.html(context.code[Number(attributes["data-andromeda-code"])]);
    }
    if ("data-andromeda-heading" in attributes) {
      attributes.id = context.headings[Number(attributes["data-andromeda-heading"])];
      delete attributes["data-andromeda-heading"];
    }
    if ("data-andromeda-image" in attributes) {
      attributes.src = context.images[Number(attributes["data-andromeda-image"])];
      delete attributes["data-andromeda-image"];
    }

    let attributeText = "";
    for (const key of Object.keys(attributes)) attributeText += addAttribute(attributes[key], key);

    if ((children == null || children === "") && VOID_ELEMENTS.test(tag)) {
      return out.html(`<${tag}${attributeText}/>`);
    }
    out.html(`<${tag}${attributeText}>`);
    if (tag === "style" && typeof children === "string") out.html(children.replaceAll("<", "\\3C "));
    else if (children != null) await renderNode(children, out, context);
    out.html(`</${tag}>`);
  }

  // Children carrying a `slot` attribute go to that slot, as in Astro's
  // `transformSlots`; the rest are the default slot (`content`).
  async function renderComponent(name, props, out, context) {
    const { children, ...rest } = props;
    const slotted = {};
    const content = [];
    for (const child of [].concat(children == null ? [] : children)) {
      if (isVNode(child) && typeof child.props.slot === "string") {
        const { slot, ...childProps } = child.props;
        (slotted[slot] = slotted[slot] || []).push({ ...child, props: childProps });
      } else {
        content.push(child);
      }
    }

    const slots = {};
    for (const [slot, nodes] of Object.entries(slotted)) slots[slot] = await segmentsOf(nodes, context);
    const call = {
      component: name,
      props: await serializeProps(rest, context),
      children: await segmentsOf(content, context),
      slots,
    };
    out.component(call);
  }

  async function segmentsOf(node, context) {
    const out = new Output();
    await renderNode(node, out, context);
    return out.segments;
  }

  // Props cross to Ruby as JSON. JSX in a prop is rendered and passed as
  // HTML ({$$html: segments}); an imported image stays a reference the host
  // turns back into an Andromeda::Image; functions and undefined drop out.
  async function serializeProps(value, context) {
    if (isVNode(value)) return { $$html: await segmentsOf(value, context) };
    if (value instanceof HTMLString) return { $$html: [value.value] };
    if (value instanceof Date) return value.toISOString();
    if (Array.isArray(value)) {
      const items = [];
      for (const item of value) {
        const serialized = await serializeProps(item, context);
        items.push(serialized === undefined ? null : serialized);
      }
      return items;
    }
    if (value && typeof value === "object") {
      if (IMAGE in value) return { [IMAGE]: value[IMAGE] };
      if (value[COMPONENT]) return undefined;
      const result = {};
      for (const key of Object.keys(value)) {
        const serialized = await serializeProps(value[key], context);
        if (serialized !== undefined) result[key] = serialized;
      }
      return result;
    }
    if (typeof value === "function" || typeof value === "symbol" || value === undefined) return undefined;
    if (typeof value === "number" && !Number.isFinite(value)) return null;
    return value;
  }

  // ---- Modules ----

  // A component, named for the host. Its capitalized properties are
  // components too, so `<Tabs.Item>` works whether `Tabs` was imported or
  // not.
  function componentMarker(name) {
    return new Proxy({ [COMPONENT]: name }, {
      get(target, key) {
        if (key in target) return target[key];
        return typeof key === "string" && /^[A-Z]/.test(key) ? componentMarker(`${name}.${key}`) : undefined;
      },
    });
  }

  // Component tags the module looks up in `props.components` rather than
  // binding by import (`Tabs.Item` reads `Tabs`).
  function componentsFor(names) {
    const components = { Fragment };
    for (const name of names) {
      const top = name.split(".")[0];
      if (!Object.prototype.hasOwnProperty.call(components, top)) components[top] = componentMarker(top);
    }
    return components;
  }

  function reviveFrontmatter(value) {
    if (Array.isArray(value)) return value.map(reviveFrontmatter);
    if (value && typeof value === "object") {
      if (typeof value.$$date === "string" && Object.keys(value).length === 1) return new Date(value.$$date);
      const result = {};
      for (const key of Object.keys(value)) result[key] = reviveFrontmatter(value[key]);
      return result;
    }
    return value;
  }

  function moduleLoader(input) {
    const namespaces = new Map();
    const loading = new Set();
    const frontmatter = reviveFrontmatter(input.frontmatter || {});

    function namespaceFor(record) {
      switch (record.kind) {
        case "json": {
          const value = record.value;
          const named = value && typeof value === "object" && !Array.isArray(value) ? value : {};
          return Object.freeze({ ...named, default: value });
        }
        case "image":
          return Object.freeze({ default: record.value });
        case "component":
          // A proxy, since a bare specifier's exports are not known: any
          // capitalized name is a component, as the host resolves it.
          return new Proxy({}, {
            get(_target, key) {
              if (typeof key !== "string") return undefined;
              if (Object.prototype.hasOwnProperty.call(record.names, key)) return componentMarker(record.names[key]);
              return /^[A-Z]/.test(key) ? componentMarker(key) : undefined;
            },
          });
        default:
          throw new Error(`Unknown module kind: ${record.kind}`);
      }
    }

    async function load(id) {
      if (namespaces.has(id)) return namespaces.get(id);
      if (id === "andromeda/jsx-runtime") return jsxRuntime;
      const record = input.modules[id];
      if (!record) throw new Error(`Module not found: ${id}`);
      if (record.kind !== "code") {
        const namespace = namespaceFor(record);
        namespaces.set(id, namespace);
        return namespace;
      }
      if (loading.has(id)) throw new Error(`Circular import of ${id}`);
      loading.add(id);
      // Every import is loaded before the module body runs, so `__import`
      // can hand out finished namespaces synchronously.
      for (const target of Object.values(record.imports)) await load(target);
      // Only MDX reads `frontmatter`; a JavaScript module may declare its own.
      const parameters = id === input.entry ? ["__import", "frontmatter"] : ["__import"];
      const run = new AsyncFunction(...parameters, record.code);
      const namespace = await run((specifier) => {
        const target = record.imports[specifier];
        return target === "andromeda/jsx-runtime" ? jsxRuntime : namespaces.get(target);
      }, frontmatter);
      loading.delete(id);
      namespaces.set(id, Object.freeze(namespace));
      return namespace;
    }

    return { load, frontmatter };
  }

  async function render(input) {
    const { load } = moduleLoader(input);
    const entry = await load(input.entry);
    const content = entry.default;
    if (typeof content !== "function") throw new Error("The MDX module has no default export");
    const context = { headings: input.headings || [], code: input.code || [], images: input.images || [] };
    const tree = await content({ components: componentsFor(input.components || []) });
    return segmentsOf(tree, context);
  }

  globalThis.__andromedaRender = async function (inputJSON) {
    try {
      const segments = await render(JSON.parse(inputJSON));
      return JSON.stringify({ ok: true, segments });
    } catch (error) {
      const message = error && error.message ? `${error.name || "Error"}: ${error.message}` : String(error);
      return JSON.stringify({ ok: false, error: message });
    }
  };
})();
