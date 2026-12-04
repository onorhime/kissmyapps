# Content hub

A brand lists pages of its own site that creators can share, such as lessons, articles or a
sample class. Every creator link can open any of them: the link gets `?content=<page key>`,
the click is recorded and credited exactly as on the link itself (same channel, same window,
same commission), and the visitor lands on that page with `kma_click` instead of the landing
page.

## Where it lives

- Merchant console, Program page, "Content hub" panel: add a page (title, address, optional
  description), edit, move up or down, remove. Owners and admins change it; other roles read it.
  Each page shows the clicks and sales it brought in the last 30 days across all creators.
- Partner dashboard, "Content hub" page (`#content`): the pages of the chosen program, each with
  the creator's link, a "Link for" picker (main link, a channel or a custom link), a preview
  link to the page itself, and what the creator's clicks on it brought in the last 30 days.

## Rules

- A page must be a public https address on the same site as the program's landing page: the
  landing page's registrable domain or a subdomain of it (`marathon.speaksix.com` allows
  `speaksix.com` and `study.speaksix.com`). Shared hosting domains such as `vercel.app` and
  two-part country endings such as `co.uk` are kept apart.
- A page's key comes from its first title and never changes, so links already shared keep
  working when the title or address changes. A removed page keeps its key: its links open the
  landing page, and a new page never takes the key.
- Up to 100 pages per program.
- The pages need the KissMyApps web snippet, like the landing page, so the click reaches the
  sale.
- An unknown, removed or malformed key opens the landing page. While a link cannot be credited
  (program paused, creator removed), a page link still opens the page and records nothing.

## Database and redirect

Migration `20261204130000_program_content_pages.sql`, DB suite `100_program_content_pages.sql`.

| Object | Who | What |
| --- | --- | --- |
| `program_pages` | service role only | the pages, with `key`, `position`, `status` active or removed |
| `program_page_clicks` | service role only | which page a click opened |
| `workspace_program_pages(p_workspace_id)` | any workspace role | `{program, can_manage, site, pages}` |
| `workspace_program_save_page(p_workspace_id, p_input)` | owner, admin | add `{title, url, description}` or change `{id, ...}` |
| `workspace_program_remove_page(p_workspace_id, p_page)` | owner, admin | removes a page |
| `workspace_program_move_page(p_workspace_id, p_page, p_direction)` | owner, admin | `up` or `down` |
| `partner_program_pages()` | signed-in creator | pages of the programs they are an active member of |
| `register_program_page_click(p_path, p_page, p_context)` | service role | used by `tracking-redirect` |

The `tracking-redirect` function calls `register_program_page_click` when a readable link has a
well-formed `content` value, and falls back to the plain click when the database does not have
the function yet. Deploy the migration and the function together; nothing to switch on.
