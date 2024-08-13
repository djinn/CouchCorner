[
  inputs: ["{mix,.formatter}.exs", "{config,apps,test}/**/*.{ex,exs}"],
  line_length: 100,
  import_deps: [:plug],
  subdirectories: ["apps/*"]
]
