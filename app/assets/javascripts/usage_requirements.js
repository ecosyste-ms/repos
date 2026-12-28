document.addEventListener("focusin", async function (event) {
  const input = event.target
  if (!input.matches("input[data-requirements-url]")) return

  const url = new URL(input.dataset.requirementsUrl, window.location.origin)
  for (const key of ["kind", "file_kind"]) {
    const value = input.form.elements[key].value
    if (value) url.searchParams.set(key, value)
  }
  if (input.dataset.source === url.href) return
  input.dataset.source = url.href
  input.list.replaceChildren()

  try {
    const response = await fetch(url)
    if (!response.ok) throw new Error(response.status)
    const rows = await response.json()
    if (input.dataset.source !== url.href) return
    for (const row of rows) {
      const count = row.dependents_count.toLocaleString()
      input.list.append(new Option(count + (row.dependents_count === 1 ? " repository" : " repositories"), row.requirement))
    }
  } catch {
    if (input.dataset.source === url.href) delete input.dataset.source
  }
})
