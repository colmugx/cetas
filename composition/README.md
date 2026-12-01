# Cetas composition

## Authority and ownership

Public composition is defined by the checked-in `recipe.mbt` files and their corresponding `moon.pkg` and `moon.mod` declarations. The CSV in this directory is a historical inventory, not a source for public builds.

- `cetas-core` owns Cetas product semantics: identity, session/agent lifecycle, prompts, routing, policy and product ordering.
- The composition roots in `cetas-run/lib`, `cetas-acp/lib`, `cetas-js/lib` and `cetas-console/console` bind concrete extensions and host adapters. Go and Web use Console composition.
- `recipes.csv` retains historical vocabulary and migration context. Do not update it as a second live capability matrix.

## Historical vocabulary

- `section=general` / `section=special`: shared or host-specific capability.
- `scope=base` / `scope=core` / `scope=host`: infrastructure, recipe-constructed capability or host integration in the historical inventory.
- `runtime_key`: logical capability identifier; for example Bash and PowerShell both implement `shell`.

## Developer workflow

Change the relevant checked-in recipe and its explicit dependencies together. From the repository root:

```sh
moon update
moon check --deny-warn
```

Do not generate duplicate public recipes or introduce dependency fallbacks. A selected capability whose module or target is unavailable must fail the build. Historical/private migration tooling is outside the public build contract; verify its actual consumers before removing historical files.
