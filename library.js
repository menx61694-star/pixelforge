(() => {
  const SUPABASE_URL = "https://zeueivmdzhkhonkyllij.supabase.co";
  const SUPABASE_PUBLISHABLE_KEY = "sb_publishable_sTs9Niej0BbWOw1vITV_jA_utoWwsw3";
  const PUBLIC_BUCKET = "public-documents";
  function getVisitorSessionId() {
    const key = "pixelforge_analytics_session_v1";
    try {
      let id = sessionStorage.getItem(key);
      if (!id) { id = crypto.randomUUID(); sessionStorage.setItem(key, id); }
      return id;
    } catch (_) { return null; }
  }
  fetch(SUPABASE_URL + "/functions/v1/analytics?action=collect", {
    method: "POST", headers: { "apikey": SUPABASE_PUBLISHABLE_KEY, "Content-Type": "application/json" },
    body: JSON.stringify({ pagePath: window.location.pathname || "/", visitorSessionId: getVisitorSessionId() }),
    keepalive: true, headers: { "apikey": SUPABASE_PUBLISHABLE_KEY }, credentials: "omit"
  }).catch(() => {});
  const categories = [{"slug":"pdf-documents","name":"PDF Documents","desc":"Published PDF files and downloadable documents."},{"slug":"study-notes","name":"Study Notes","desc":"Organized notes and learning material."},{"slug":"books-resources","name":"Books & Resources","desc":"Helpful books, references and learning resources."},{"slug":"other-documents","name":"Other Documents","desc":"Additional public documents and useful files."},{"slug":"exam-materials","name":"Exam Materials","desc":"Exam-focused notes, practice material and preparation files."},{"slug":"technology-guides","name":"Technology Guides","desc":"Practical technology guides, tutorials and references."}];
  const root = document.querySelector("[data-library]");
  if (!root) return;
  const categorySlug = root.dataset.category || "all";
  const active = categories.find(item => item.slug === categorySlug);
  const title = document.getElementById("library-title");
  const description = document.getElementById("library-description");
  const heading = document.getElementById("documents-heading");
  const search = document.getElementById("library-search-input");
  const searchButton = document.getElementById("library-search-button");
  const categoryFilter = document.getElementById("library-category-filter");
  const typeFilter = document.getElementById("library-type-filter");
  const subcategoryPicker = document.getElementById("library-subcategory-picker");
  const subcategoryFilter = document.getElementById("library-subcategory-filter");
  const searchFilters = document.getElementById("library-search-filters");
  const searchHint = document.getElementById("library-search-hint");
  const loadMoreButton = document.getElementById("library-load-more");
  const previewDialog = document.getElementById("pdf-preview-dialog");
  const previewRenderer = document.getElementById("pdf-preview-renderer");
  const previewPageLabel = document.getElementById("pdf-preview-page-label");
  const previewPrev = document.getElementById("pdf-preview-prev");
  const previewNext = document.getElementById("pdf-preview-next");
  const previewZoomOut = document.getElementById("pdf-preview-zoom-out");
  const previewZoomIn = document.getElementById("pdf-preview-zoom-in");
  const previewTitle = document.getElementById("pdf-preview-title");
  const previewOpenLink = document.getElementById("pdf-preview-open");
  const previewClose = document.getElementById("pdf-preview-close");
  const previewFullscreen = document.getElementById("pdf-preview-fullscreen");
  const grid = document.getElementById("document-grid");
  const count = document.getElementById("library-count");
  const cards = document.getElementById("category-grid");
  const categoryHeading = document.querySelector(".library-category-heading");
  const viewToolbar = document.getElementById("library-personal-toolbar");
  const viewHint = document.getElementById("library-view-hint");
  const FAVORITES_KEY = "pixelforge-library-favorites-v1";
  const RECENT_KEY = "pixelforge-library-recent-v1";
  function readLocalList(key) {
    try { const value = JSON.parse(localStorage.getItem(key) || "[]"); return Array.isArray(value) ? value : []; } catch (_) { return []; }
  }
  function writeLocalList(key, value) { try { localStorage.setItem(key, JSON.stringify(value)); } catch (_) {} }
  function documentKey(doc) { return String(doc.source || "") + ":" + String(doc.resourceId || doc.url || doc.title || ""); }
  function documentAddedAt(doc) { const value = doc.addedAt || doc.updatedAt || ""; const time = Date.parse(value); return Number.isFinite(time) ? time : 0; }
  const viewDescriptions = {
    all: "Browse all published resources.",
    favorites: "Your saved resources are stored only in this browser.",
    recent: "Resources you recently opened or previewed on this browser.",
    new: "Resources added or updated in the last 30 days."
  };
  const state = { documents: [], loading: false, view: "all", favorites: readLocalList(FAVORITES_KEY), recent: readLocalList(RECENT_KEY), searchConfig: { enabled: true, smartEnabled: true, filtersEnabled: true, maxResults: 30, placeholder: "Search documents, notes and guides…", pdfPreviewEnabled: true }, visibleLimit: 30, pdfPreviewEnabled: true };
  const params = new URLSearchParams(window.location.search);
  search.value = params.get("q") || "";
  if (categoryFilter) categoryFilter.value = params.get("category") || (active ? active.slug : "");
  if (typeFilter) typeFilter.value = params.get("type") || "all";
  if (active) {
    title.textContent = active.name;
    description.textContent = active.desc;
    heading.textContent = active.name;
  }
  function updateCategoryCards() {
    const selected = categoryFilter ? categoryFilter.value : "";
    cards?.querySelectorAll("[data-category-slug]").forEach(card => {
      const isActive = card.dataset.categorySlug === selected;
      card.classList.toggle("active", isActive);
      card.setAttribute("aria-pressed", String(isActive));
    });
  }
  categories.forEach(item => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "category-card";
    button.dataset.categorySlug = item.slug;
    button.setAttribute("aria-pressed", "false");
    const strong = document.createElement("strong");
    strong.textContent = item.name;
    const span = document.createElement("span");
    span.textContent = item.desc;
    button.append(strong, span);
    button.addEventListener("click", () => {
      if (!categoryFilter || categoryFilter.value === item.slug) return;
      categoryFilter.value = item.slug;
      categoryFilter.dispatchEvent(new Event("change", { bubbles: true }));
      updateCategoryCards();
    });
    cards?.append(button);
  });
  updateCategoryCards();
  function syncSearchLayout() {
    const searching = Boolean(search.value.trim());
    root.classList.toggle("library-search-active", searching);
    const selected = categories.find(item => item.slug === (categoryFilter ? categoryFilter.value : "")) || active;
    heading.textContent = searching ? "Search results" : (selected ? selected.name : "Published documents");
    heading.setAttribute("aria-live", "polite");
  }
  function showState(message, isError = false) {
    const p = document.createElement("p");
    p.className = "library-state" + (isError ? " error" : "");
    p.textContent = message;
    grid.replaceChildren(p);
    count.textContent = "";
  }
  function niceName(name) {
    return name.replace(/^5PcOkyDEcNc1puSeB2lQ6dLFVOF2-/, "").replace(/^\d{10,}-[0-9a-f-]{36}-/i, "").replace(/[-_]+/g, " ").replace(/\.(pdf|png|jpe?g)$/i, "");
  }
  function editDistanceAtMostOne(a, b) {
    if (Math.abs(a.length - b.length) > 1) return false;
    let i = 0, j = 0, edits = 0;
    while (i < a.length && j < b.length) {
      if (a[i] === b[j]) { i++; j++; continue; }
      if (++edits > 1) return false;
      if (a.length > b.length) i++;
      else if (b.length > a.length) j++;
      else { i++; j++; }
    }
    return edits + ((i < a.length || j < b.length) ? 1 : 0) <= 1;
  }
  function searchScore(doc, query) {
    if (!query) return 0;
    const title = doc.title.toLowerCase(), category = doc.category.toLowerCase(), ext = doc.ext.toLowerCase();
    const subcategory = String(doc.subcategory || "").toLowerCase();
    const tags = (Array.isArray(doc.tags) ? doc.tags : []).join(" ").toLowerCase();
    const full = title + " " + category + " " + subcategory + " " + ext + " " + tags;
    if (full.includes(query)) return title.includes(query) ? 100 : 70;
    if (!state.searchConfig.smartEnabled) return -1;
    const tokens = query.split(/\s+/).filter(Boolean);
    let score = 0;
    for (const token of tokens) {
      if (title.includes(token)) score += 20;
      else if (category.includes(token) || subcategory.includes(token) || ext.includes(token)) score += 12;
      else if (tags.split(/\s+/).some(tag => tag.includes(token))) score += 30;
      else {
        const candidates = title.split(/[^a-z0-9]+/).concat(category.split(/[^a-z0-9]+/));
        if (token.length >= 4 && candidates.some(word => word && editDistanceAtMostOne(word, token))) score += 7;
        else return -1;
      }
    }
    return score;
  }

  let activePdfDocument = null, activePdfPage = 1, activePdfScale = 1.15, activePdfRenderTask = null;
  let pdfJsPromise = null;
  function ensurePdfJs() {
    if (window.pdfjsLib) return Promise.resolve(window.pdfjsLib);
    if (pdfJsPromise) return pdfJsPromise;
    pdfJsPromise = new Promise((resolve, reject) => {
      const script = document.createElement("script");
      script.src = "https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.min.js";
      script.integrity = "sha384-/1qUCSGwTur9vjf/z9lmu/eCUYbpOTgSjmpbMQZ1/CtX2v/WcAIKqRv+U1DUCG6e";
      script.crossOrigin = "anonymous";
      script.onload = () => {
        if (!window.pdfjsLib) {
          pdfJsPromise = null;
          script.remove();
          return reject(new Error("PDF viewer library did not initialize."));
        }
        window.pdfjsLib.GlobalWorkerOptions.workerSrc = "https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.worker.min.js";
        resolve(window.pdfjsLib);
      };
      script.onerror = () => {
        pdfJsPromise = null;
        script.remove();
        reject(new Error("Secure PDF viewer could not load. Check your internet connection and retry."));
      };
      document.head.append(script);
    });
    return pdfJsPromise;
  }
  async function renderSecurePdfPage() {
    if (!activePdfDocument || !previewRenderer) return;
    if (activePdfRenderTask) { try { activePdfRenderTask.cancel(); } catch (_) {} activePdfRenderTask = null; }
    previewRenderer.replaceChildren();
    const loading = document.createElement("p"); loading.className = "pdf-preview-loading"; loading.textContent = "Rendering page…"; previewRenderer.append(loading);
    try {
      const page = await activePdfDocument.getPage(activePdfPage);
      const base = page.getViewport({ scale: 1 });
      const availableWidth = Math.max(280, previewRenderer.clientWidth - 28);
      const fitScale = Math.min(1.5, availableWidth / base.width);
      const viewport = page.getViewport({ scale: Math.max(0.5, fitScale * activePdfScale / 1.15) });
      const pixelRatio = Math.min(window.devicePixelRatio || 1, 2);
      const canvas = document.createElement("canvas");
      canvas.width = Math.floor(viewport.width * pixelRatio);
      canvas.height = Math.floor(viewport.height * pixelRatio);
      canvas.style.width = viewport.width + "px";
      canvas.style.height = viewport.height + "px";
      canvas.setAttribute("aria-label", "PDF page " + activePdfPage + ". Clickable PDF links are disabled.");
      previewRenderer.replaceChildren(canvas);
      const context = canvas.getContext("2d", { alpha: false });
      const renderTask = page.render({ canvasContext: context, viewport, transform: pixelRatio === 1 ? null : [pixelRatio, 0, 0, pixelRatio, 0, 0] });
      activePdfRenderTask = renderTask;
      await renderTask.promise;
      activePdfRenderTask = null;
      if (previewPageLabel) previewPageLabel.textContent = "Page " + activePdfPage + " of " + activePdfDocument.numPages;
      if (previewPrev) previewPrev.disabled = activePdfPage <= 1;
      if (previewNext) previewNext.disabled = activePdfPage >= activePdfDocument.numPages;
    } catch (error) {
      if (error?.name === "RenderingCancelledException") return;
      previewRenderer.replaceChildren();
      const message = document.createElement("p"); message.className = "pdf-preview-error";
      message.textContent = "This PDF could not be rendered here. " + (error?.message || "Please try again.");
      previewRenderer.append(message);
    }
  }
  async function openSecurePdf(doc) {
    if (!previewDialog || !previewRenderer) return;
    previewTitle.textContent = doc.title;
    previewRenderer.replaceChildren();
    const loading = document.createElement("p"); loading.className = "pdf-preview-loading"; loading.textContent = "Loading secure PDF viewer…"; previewRenderer.append(loading);
    if (typeof previewDialog.showModal === "function") previewDialog.showModal();
    try {
      const pdfjs = await ensurePdfJs();
      activePdfDocument?.destroy?.();
      activePdfDocument = await pdfjs.getDocument({ url: doc.url, withCredentials: false }).promise;
      activePdfPage = 1; activePdfScale = 1.15;
      await renderSecurePdfPage();
    } catch (error) {
      previewRenderer.replaceChildren();
      const message = document.createElement("p"); message.className = "pdf-preview-error";
      message.textContent = "PDF could not be opened in the secure viewer. " + (error?.message || "Please retry.");
      previewRenderer.append(message);
    }
  }

  function render() {
    const q = search.value.trim().toLowerCase();
    syncSearchLayout();
    const selectedCategory = categoryFilter ? categoryFilter.value : (active ? active.slug : "");
    const selectedType = typeFilter ? typeFilter.value : "all";
    const selectedSubcategory = subcategoryFilter ? subcategoryFilter.value : "";
    const recentIds = new Set(state.recent.map(item => typeof item === "string" ? item : item?.id).filter(Boolean));
    const cutoff = Date.now() - 30 * 24 * 60 * 60 * 1000;
    if (!selectedCategory) {
      if (loadMoreButton) loadMoreButton.hidden = true;
      return showState("Choose a category above to view only the documents published in that category.");
    }
    const ranked = state.documents.map(doc => ({ doc, score: searchScore(doc, q) }))
      .filter(item => item.score >= 0)
      .filter(({ doc }) => doc.categorySlug === selectedCategory)
      .filter(({ doc }) => !selectedSubcategory || String(doc.subcategory || "").toLowerCase() === selectedSubcategory.toLowerCase())
      .filter(({ doc }) => state.view === "all" ||
        (state.view === "favorites" && state.favorites.includes(documentKey(doc))) ||
        (state.view === "recent" && recentIds.has(documentKey(doc))) ||
        (state.view === "new" && documentAddedAt(doc) >= cutoff))
      .filter(({ doc }) => {
        const ext = doc.ext.toLowerCase();
        return selectedType === "all" ||
          (selectedType === "pdf" && ext === "pdf") ||
          (selectedType === "image" && ["png","jpg","jpeg","webp","gif"].includes(ext)) ||
          (selectedType === "other" && !["pdf","png","jpg","jpeg","webp","gif"].includes(ext));
      });
    if (q && state.searchConfig.smartEnabled) ranked.sort((a, b) => b.score - a.score);
    if (state.view === "recent") ranked.sort((a, b) => state.recent.findIndex(item => (typeof item === "string" ? item : item?.id) === documentKey(a.doc)) - state.recent.findIndex(item => (typeof item === "string" ? item : item?.id) === documentKey(b.doc)));
    if (state.view === "new") ranked.sort((a, b) => documentAddedAt(b.doc) - documentAddedAt(a.doc));
    const docs = ranked.map(item => item.doc);
    count.textContent = (state.view === "all" ? "" : ({favorites:"Favorites · ",recent:"Recently viewed · ",new:"New this month · "}[state.view] || "")) +
      docs.length + (docs.length === 1 ? " result" : " results") +
      (docs.length > state.visibleLimit ? " · showing " + state.visibleLimit : "");
    if (!docs.length) {
      if (loadMoreButton) loadMoreButton.hidden = true;
      return showState(q ? "No published documents match your search and filters. Try another keyword or remove a filter." : "No documents have been published in this section yet.");
    }
    grid.replaceChildren();
    docs.slice(0, state.visibleLimit).forEach(doc => {
      const card = document.createElement("article"); card.className = "document-card";
      const icon = document.createElement("span"); icon.className = "document-icon"; icon.textContent = doc.ext.toUpperCase();
      const h3 = document.createElement("h3"); h3.textContent = doc.title;
      const p = document.createElement("p"); p.textContent = doc.category + (doc.subcategory ? " · " + doc.subcategory : "");
      const favoriteButton = document.createElement("button");
      favoriteButton.type = "button";
      favoriteButton.className = "document-favorite-button";
      const favoriteKey = documentKey(doc);
      const updateFavoriteLabel = () => {
        const isFavorite = state.favorites.includes(favoriteKey);
        favoriteButton.textContent = isFavorite ? "★ Saved to favorites" : "☆ Add to favorites";
        favoriteButton.setAttribute("aria-pressed", String(isFavorite));
        favoriteButton.setAttribute("aria-label", isFavorite ? "Remove from favorites" : "Add to favorites");
      };
      updateFavoriteLabel();
      favoriteButton.addEventListener("click", () => {
        state.favorites = state.favorites.includes(favoriteKey)
          ? state.favorites.filter(key => key !== favoriteKey)
          : [...state.favorites, favoriteKey];
        writeLocalList(FAVORITES_KEY, state.favorites);
        render();
      });
      const tagList = document.createElement("div"); tagList.className = "document-tags";
      (Array.isArray(doc.tags) ? doc.tags : []).forEach(tag => {
        const tagButton = document.createElement("button");
        tagButton.type = "button"; tagButton.className = "document-tag"; tagButton.textContent = tag;
        tagButton.addEventListener("click", () => { search.value = tag; state.visibleLimit = state.searchConfig.maxResults; render(); search.focus(); });
        tagList.append(tagButton);
      });
      const isPdf = doc.ext.toLowerCase() === "pdf";
      const a = document.createElement("a"); a.href = doc.url; a.target = "_blank"; a.rel = "noopener noreferrer"; a.textContent = isPdf && state.searchConfig.pdfPreviewEnabled ? "Open document" : "Open document ↗";
      if (isPdf) a.addEventListener("click", event => { event.preventDefault(); recordRecent(); openSecurePdf(doc); });
      function recordRecent() {
        const key = documentKey(doc);
        state.recent = [{ id: key, title: doc.title, viewedAt: Date.now() }, ...state.recent.filter(item => (typeof item === "string" ? item : item?.id) !== key)].slice(0, 39);
        writeLocalList(RECENT_KEY, state.recent);
      }
      let previewButton = null;
      if (state.searchConfig.pdfPreviewEnabled && isPdf && previewDialog && previewRenderer) {
        previewButton = document.createElement("button");
        previewButton.type = "button"; previewButton.className = "document-preview-button"; previewButton.textContent = "Preview PDF";
        previewButton.addEventListener("click", () => { recordRecent(); openSecurePdf(doc); });
      }
      a.addEventListener("click", () => {
        recordRecent();
        if (!doc.resourceId || !["supabase","google_drive"].includes(doc.source)) return;
        try {
          let visitorId = sessionStorage.getItem("pf-resource-visitor");
          if (!visitorId) { visitorId = crypto.randomUUID(); sessionStorage.setItem("pf-resource-visitor", visitorId); }
          fetch(SUPABASE_URL + "/functions/v1/site-settings?action=track-resource", {
            method: "POST", headers: { "Content-Type": "application/json" }, credentials: "omit", keepalive: true,
            body: JSON.stringify({ source: doc.source, resourceId: doc.resourceId, visitorId })
          }).catch(() => {});
        } catch (_) { /* Tracking is optional; never block opening a document. */ }
      });
      card.append(icon, h3, p, favoriteButton);
      if (tagList.childElementCount) card.append(tagList);
      if (previewButton) card.append(previewButton);
      card.append(a); grid.append(card);
    });
    if (loadMoreButton) loadMoreButton.hidden = docs.length <= state.visibleLimit;
  }
  function updateSubcategoryOptions() {
    if (!subcategoryFilter || !subcategoryPicker) return;
    const selectedCategory = categoryFilter ? categoryFilter.value : "";
    const values = [...new Set(state.documents
      .filter(doc => doc.categorySlug === selectedCategory && String(doc.subcategory || "").trim())
      .map(doc => String(doc.subcategory).trim()))].sort((a, b) => a.localeCompare(b));
    const previous = subcategoryFilter.value;
    subcategoryFilter.replaceChildren();
    const all = document.createElement("option"); all.value = ""; all.textContent = "All sections"; subcategoryFilter.append(all);
    values.forEach(value => { const option = document.createElement("option"); option.value = value; option.textContent = value; subcategoryFilter.append(option); });
    subcategoryPicker.hidden = values.length === 0;
    subcategoryFilter.value = values.includes(previous) ? previous : "";
  }

  async function loadSearchConfig() {
    try {
      const response = await fetch(SUPABASE_URL + "/functions/v1/site-settings?action=public-content", { headers: { "apikey": SUPABASE_PUBLISHABLE_KEY }, credentials: "omit" });
      if (!response.ok) throw new Error("Search settings unavailable");
      const payload = await response.json(), config = payload.search || {};
      state.searchConfig = {
        enabled: config.enabled === true, smartEnabled: config.smartEnabled !== false,
        filtersEnabled: config.filtersEnabled !== false,
        maxResults: Number.isInteger(config.maxResults) ? Math.min(100, Math.max(6, config.maxResults)) : 30,
        placeholder: typeof config.placeholder === "string" ? config.placeholder : "Search documents, notes and guides…",
        pdfPreviewEnabled: payload.library?.pdfPreviewEnabled !== false
      };
    } catch (_) { /* Keep local fallback settings if the public settings service is unavailable. */ }
    state.visibleLimit = state.searchConfig.maxResults;
    if (!state.searchConfig.enabled) {
      search.closest(".library-search").hidden = true;
      if (searchFilters) searchFilters.hidden = true;
      if (searchHint) searchHint.hidden = true;
      search.value = "";
    } else {
      search.placeholder = state.searchConfig.placeholder;
      if (searchFilters) searchFilters.hidden = !state.searchConfig.filtersEnabled;
      if (searchHint) searchHint.hidden = false;
    }
    if (categoryFilter && active && !categoryFilter.value) categoryFilter.value = active.slug;
    updateCategoryCards();
  }

  async function load() {
    // Start the settings request immediately, but do not make document loading wait for it.
    const configPromise = loadSearchConfig();
    if (!window.supabase || !window.supabase.createClient) {
      await configPromise;
      return showState("The document library service could not load. Please refresh later.", true);
    }
    const client = window.supabase.createClient(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY);
    const selectedSlug = categoryFilter ? categoryFilter.value : (active ? active.slug : "");
    if (!selectedSlug) {
      state.documents = [];
      updateSubcategoryOptions();
      await configPromise;
      return showState("Choose a category above to view its published documents. PDFs from other categories will stay hidden.");
    }
    const selected = categories.filter(category => category.slug === selectedSlug);
    if (!selected.length) {
      await configPromise;
      return showState("Choose a valid document category.", true);
    }
    try {
      showState("Loading published documents…");

      // Storage category listings and the public Google Drive listing are independent;
      // fetch them concurrently so the Drive request does not add a second network wait.
      const storagePromise = Promise.all(selected.map(async category => {
        const { data, error } = await client.storage.from(PUBLIC_BUCKET).list(category.slug, {
          limit: 100, offset: 0, sortBy: { column: "created_at", order: "desc" }
        });
        if (error) throw error;
        return (data || []).filter(file => file.name && !file.name.endsWith("/")).map(file => {
          const path = category.slug + "/" + file.name;
          const { data: publicData } = client.storage.from(PUBLIC_BUCKET).getPublicUrl(path);
          const bytes = Number(file.metadata && file.metadata.size || 0);
          const size = bytes >= 1048576 ? (bytes / 1048576).toFixed(1) + " MB" : Math.max(1, Math.round(bytes / 1024)) + " KB";
          const ext = (file.name.split(".").pop() || "FILE").slice(0, 4);
          const customMetadata = Object.assign({}, file.metadata || {}, file.user_metadata || {});
          return { title: niceName(file.name), category: category.name, categorySlug: category.slug, subcategory: typeof customMetadata.subcategory === "string" ? customMetadata.subcategory : "", url: publicData.publicUrl, size, ext, source: "supabase", resourceId: path, addedAt: file.created_at || file.updated_at || "", updatedAt: file.updated_at || "", tags: Array.isArray(customMetadata.tags) ? customMetadata.tags : [] };
        });
      }));

      const drivePromise = (async () => {
        try {
          const driveResponse = await fetch(SUPABASE_URL + "/functions/v1/google-drive-files?action=public-list", { headers: { "apikey": SUPABASE_PUBLISHABLE_KEY }, credentials: "omit" });
          const drivePayload = await driveResponse.json();
          if (!driveResponse.ok) throw new Error(drivePayload.error || "Published Drive documents could not be loaded.");
          return (drivePayload.documents || [])
            .filter(doc => selected.some(category => category.slug === doc.category))
            .map(doc => ({
              title: doc.title || "Google Drive document",
              category: categories.find(category => category.slug === doc.category)?.name || doc.category,
              categorySlug: doc.category,
              url: SUPABASE_URL + "/functions/v1/google-drive-files?action=public-download&id=" + encodeURIComponent(doc.drive_file_id),
              size: doc.size_bytes ? (doc.size_bytes >= 1048576 ? (doc.size_bytes / 1048576).toFixed(1) + " MB" : Math.max(1, Math.round(doc.size_bytes / 1024)) + " KB") : "Size unavailable",
              ext: (doc.title || "").split(".").pop()?.slice(0, 4) || "FILE",
              source: "google_drive",
              resourceId: doc.drive_file_id,
              addedAt: doc.updated_at || "",
              updatedAt: doc.updated_at || "",
              subcategory: typeof doc.subcategory === "string" ? doc.subcategory : "",
              tags: Array.isArray(doc.tags) ? doc.tags : []
            }));
        } catch (driveError) {
          console.warn("Published Google Drive documents could not be loaded:", driveError);
          return [];
        }
      })();

      const [results, driveDocs] = await Promise.all([storagePromise, drivePromise]);
      await configPromise;
      state.documents = results.flat().concat(driveDocs);
      updateSubcategoryOptions();
      const selectedCategoryName = categories.find(category => category.slug === selectedSlug)?.name || "Published documents";
      if (heading) heading.textContent = selectedCategoryName;
      if (viewHint) viewHint.textContent = "Showing resources in " + selectedCategoryName + ".";
      render();
    } catch (error) {
      await configPromise;
      showState("The public library is not connected yet. Admin-only files remain private. (" + (error.message || "Storage unavailable") + ")", true);
    }
  }
  previewClose?.addEventListener("click", () => { previewDialog?.close(); activePdfDocument?.destroy?.(); activePdfDocument = null; if (previewRenderer) previewRenderer.replaceChildren(); });
  previewDialog?.addEventListener("close", () => { activePdfDocument?.destroy?.(); activePdfDocument = null; if (previewRenderer) previewRenderer.replaceChildren(); });
  previewDialog?.addEventListener("click", event => { if (event.target === previewDialog) previewDialog.close(); });
  previewFullscreen?.addEventListener("click", async () => { try { if (previewRenderer?.requestFullscreen) await previewRenderer.requestFullscreen(); } catch (_) { previewTitle.textContent += " (Fullscreen unavailable)"; } });
  previewPrev?.addEventListener("click", () => { if (activePdfDocument && activePdfPage > 1) { activePdfPage--; renderSecurePdfPage(); } });
  previewNext?.addEventListener("click", () => { if (activePdfDocument && activePdfPage < activePdfDocument.numPages) { activePdfPage++; renderSecurePdfPage(); } });
  previewZoomOut?.addEventListener("click", () => { activePdfScale = Math.max(0.65, activePdfScale - 0.15); renderSecurePdfPage(); });
  previewZoomIn?.addEventListener("click", () => { activePdfScale = Math.min(2.4, activePdfScale + 0.15); renderSecurePdfPage(); });
  viewToolbar?.addEventListener("click", event => {
    const button = event.target.closest("[data-library-view]");
    if (!button) return;
    state.view = button.dataset.libraryView || "all";
    viewToolbar.querySelectorAll("[data-library-view]").forEach(item => {
      const activeView = item === button;
      item.classList.toggle("active", activeView);
      item.setAttribute("aria-pressed", String(activeView));
    });
    if (viewHint) viewHint.textContent = viewDescriptions[state.view] || viewDescriptions.all;
    state.visibleLimit = state.searchConfig.maxResults;
    render();
  });
  search.addEventListener("input", () => { state.visibleLimit = state.searchConfig.maxResults; render(); });
  function submitSearch() {
    render();
    if (search.value.trim()) heading.scrollIntoView({ behavior: "smooth", block: "start" });
    else search.focus();
  }
  searchButton?.addEventListener("click", event => { event.preventDefault(); submitSearch(); });
  search.addEventListener("keydown", event => {
    if (event.key === "Enter") { event.preventDefault(); submitSearch(); }
  });
  categoryFilter?.addEventListener("change", () => {
    state.visibleLimit = state.searchConfig.maxResults;
    if (subcategoryFilter) subcategoryFilter.value = "";
    const url = new URL(window.location.href);
    if (categoryFilter.value) url.searchParams.set("category", categoryFilter.value);
    else url.searchParams.delete("category");
    window.history.replaceState({}, "", url.toString());
    state.documents = [];
    updateCategoryCards();
    load();
  });
  subcategoryFilter?.addEventListener("change", () => { state.visibleLimit = state.searchConfig.maxResults; render(); });
  typeFilter?.addEventListener("change", () => { state.visibleLimit = state.searchConfig.maxResults; render(); });
  loadMoreButton?.addEventListener("click", () => { state.visibleLimit += state.searchConfig.maxResults; render(); });
  load();
})();