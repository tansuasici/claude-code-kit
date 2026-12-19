# What reviewers should care about here

<!-- Read by Claude Code's /code-review and Code Review (the copy on the default
     branch) and by the kit's code-reviewer agent and /review-pipeline. Replace
     every [bracket], or delete this file if you don't want one — the kit only
     re-creates it when it is missing. Add it to CODEOWNERS. -->

## Worst case

In this project the most damaging bug would be [e.g. "one tenant reading another tenant's records"]. Anything that could lead there is Important, whatever its size.

## Areas with history

- [path or module]: [what went wrong there before, so a change to it gets that check]

## Rules for findings

- Cite the file and line behind every claim about behavior.
- When one bug is an instance of a pattern, name the pattern and the other places it occurs.
- Leave out what CI already enforces, generated files and dependency lockfiles.
- Nits (style, naming, wording): five at most per review.
