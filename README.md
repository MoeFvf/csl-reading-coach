# CSL Reading Coach

Class website for Chinese (CSL) reading practice, built around a plan, monitor and evaluate reading cycle. Students sign up with a class code, pick an ACTFL-informed level and a text, plan their reading, read with a hint-only reading coach, answer questions, review the evidence and reflect. The teacher sees progress, sessions and exports in the Class view.

- `index.html`: the whole site (one page, served by GitHub Pages).
- `supabase/setup.sql`: the first database setup. `supabase/upgrade_v2.sql` and `supabase/samples_v2.sql`: the version 2 upgrade and its two sample texts.
- `supabase/functions/coach/index.ts`: the server function that calls Claude (text generation with a question check, and the reading coach). The Claude key is a Supabase secret, never in the page.
