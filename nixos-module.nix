# services.pankat: one or more pankat blogs (services.pankat.instances.<name>), each as a systemd service with nginx in
# front of it, which serves the static files (output, posts, media, assets, wasm) itself and passes only the websocket,
# the login, the drafts, the special pages and the session state to pankat; optionally keeps a git checkout of the
# documents up to date
#
# NOTE: untested on a real host, so far only checked in a NixOS VM test (no TLS/ACME, git.url only with a local
# repository)
#
#   services.pankat.instances."blog.lastlog.de" = {
#     siteUrl = "https://lastlog.de/blog";
#     port = 5000;
#     git.url = "git@github.com:you/blog.lastlog.de.git";
#     git.sshKey = "/etc/pankat/blog.lastlog.de.deploy-key";
#     # PANKAT_JWT_TOKEN=..., PANKAT_ADMIN_PASSWORD=... and PANKAT_GITHUB_WEBHOOK_SECRET=..., outside of the nix store
#     environmentFile = "/etc/pankat/blog.lastlog.de.env";
#     nginx.virtualHost = "lastlog.de";
#   };
#   services.nginx.virtualHosts."lastlog.de" = { forceSSL = true; enableACME = true; };
#
# everything of an instance is in /nixcloud.webservices/<name>/documents/ (stateDir): <name>/ (the documents, posts/
# and media/), output/ and pankat.sqlite; the theme (assets) and the wasm come from the nix store
self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.pankat;
  inherit (lib) mkOption mkIf mkMerge types optionalAttrs mapAttrs' nameValuePair filterAttrs attrValues;

  themes = [ "blog.lastlog.de" "nixcloud.io" ];

  instance = { name, config, ... }: {
    options = {
      stateDir = mkOption {
        type = types.path;
        default = "/nixcloud.webservices/${name}";
        defaultText = lib.literalExpression ''"/nixcloud.webservices/<name>"'';
        description = "Holds documents/: the input, the output and the database (pankat.sqlite).";
      };

      input = mkOption {
        type = types.path;
        default = "${config.stateDir}/documents/${name}";
        defaultText = lib.literalExpression ''"<stateDir>/documents/<name>"'';
        description = "The documents of the blog (posts/, media/), a checkout of git.url when that is set.";
      };

      output = mkOption {
        type = types.path;
        default = "${config.stateDir}/documents/output";
        defaultText = lib.literalExpression ''"<stateDir>/documents/output"'';
        description = "Where pankat writes the html, served by nginx; it can be deleted, pankat writes it again.";
      };

      theme = mkOption {
        type = types.enum (themes ++ [ "documents" ]);
        default = "blog.lastlog.de";
        description = ''
          The look of the blog: templates, pandoc lua filters, css and js. "blog.lastlog.de" or "nixcloud.io" from
          the nix store (share/pankat/themes/<theme> of the package), or "documents": a theme of your own in the
          documents of the blog (`themeDirectory` in `input`, e.g. in its git repository).
        '';
      };

      themeDirectory = mkOption {
        type = types.str;
        default = "assets";
        description = ''
          With theme = "documents": the theme's directory relative to `input`, with css/, fonts/, js/, pandoc-lua/
          and templates/ (start with a copy of a theme of pankat-rs, documents/assets).
        '';
      };

      assets = mkOption {
        type = types.path;
        default =
          if config.theme == "documents" then "${config.input}/${config.themeDirectory}"
          else "${cfg.package}/share/pankat/themes/${config.theme}";
        defaultText = lib.literalExpression ''
          if theme == "documents" then "<input>/<themeDirectory>"
          else "''${config.services.pankat.package}/share/pankat/themes/<theme>"
        '';
        description = ''
          The theme directory (css/, fonts/, js/, pandoc-lua/, templates/), set by `theme`. A derivation for an own
          theme, or any directory. Outside of the nix store, pankat is restarted when its templates or pandoc lua
          filters change (e.g. by a git pull), they are read on startup.
        '';
      };

      wasm = mkOption {
        type = types.path;
        default = "${cfg.package}/share/pankat/wasm";
        defaultText = lib.literalExpression ''"''${config.services.pankat.package}/share/pankat/wasm"'';
        description = "The pankat-wasm runtime for the live updates in the browser.";
      };

      subdir = mkOption {
        type = types.str;
        default = "/blog";
        example = "";
        description = ''The path the blog is served below, like "/blog" or "" for the root.'';
      };

      siteUrl = mkOption {
        type = types.str;
        example = "https://lastlog.de/blog";
        description = "Public base URL incl. subdir, for the label top left and the Open Graph tags.";
      };

      port = mkOption {
        type = types.port;
        example = 5000;
        description = "Port pankat listens on (all interfaces, keep it closed in the firewall), one per instance.";
      };

      flat = mkOption {
        type = types.bool;
        default = true;
        description = "Flatten the output directory (foo/bar.mdwn -> bar.html).";
      };

      environmentFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        example = "/etc/pankat/blog.lastlog.de.env";
        description = ''
          File with PANKAT_JWT_TOKEN=... (`openssl rand -hex 32`) and PANKAT_ADMIN_PASSWORD=..., kept out of the
          nix store. Without it the admin login (drafts, special pages) is disabled. With
          PANKAT_GITHUB_WEBHOOK_SECRET=... a github webhook (push events, application/json) to <siteUrl>/github-webhook
          runs git pull in `input`, which has to be a git checkout (git.url).
        '';
      };

      git = {
        url = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "git@github.com:you/blog.lastlog.de.git";
          description = ''
            Clone the documents into `input` and pull them regularly, pankat rebuilds what changed. No credentials in
            the URL, it ends up in the nix store: use git.sshKey for a private repository.
          '';
        };
        branch = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Branch to check out, the default branch of the repository when null.";
        };
        interval = mkOption {
          type = types.str;
          default = "10min";
          description = "How often to pull, a systemd time span.";
        };
        sshKey = mkOption {
          type = types.nullOr types.path;
          default = null;
          example = "/etc/pankat/blog.lastlog.de.deploy-key";
          description = ''
            Private ssh key (a read-only deploy key of the repository) for git over ssh, readable by the pankat user
            and outside of the nix store. Used by the git timer and the github webhook.
          '';
        };
      };

      nginx = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Serve the blog with nginx in the virtual host `nginx.virtualHost`.";
        };
        virtualHost = mkOption {
          type = types.str;
          default = "localhost";
          example = "lastlog.de";
          description = ''
            The nginx virtual host the locations are added to; set its serverName, serverAliases, forceSSL and
            enableACME in services.nginx.virtualHosts."<name>". Several instances can share one with different
            subdirs.
          '';
        };
        redirectRoot = mkOption {
          type = types.bool;
          default = config.subdir != "";
          defaultText = lib.literalExpression ''subdir != ""'';
          description = "Redirect / of the virtual host to the blog's `landingPage`.";
        };
        landingPage = mkOption {
          type = types.str;
          default = "index.html";
          example = "home.html";
          description = ''
            Where <subdir> and <subdir>/ (and / with redirectRoot) redirect to, relative to the subdir:
            index.html forwards to the most recent article, or a page of the blog like home.html (a special page,
            posts/home.mdwn).
          '';
        };
      };
    };
  };

  instances = cfg.instances;

  # git over ssh with git.sshKey; the host key is accepted on first use and remembered in the state directory
  gitEnv = i: optionalAttrs (i.git.sshKey != null) {
    GIT_SSH_COMMAND = "ssh -i ${i.git.sshKey} -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new "
      + "-o UserKnownHostsFile=${i.stateDir}/known_hosts";
  };

  documentsDir = i: "${i.stateDir}/documents";

  service = name: i: {
    description = "pankat blog ${name}";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ] ++ lib.optional (i.git.url != null) "pankat-${name}-git.service";
    wants = lib.optional (i.git.url != null) "pankat-${name}-git.service";
    # git for the github webhook (git pull in input)
    path = [ pkgs.pandoc pkgs.git pkgs.openssh ];
    # everything but the secrets (environmentFile), pankat.toml isn't needed
    environment = {
      RUST_LOG = "info";
      PANKAT_INPUT = i.input;
      PANKAT_OUTPUT = i.output;
      PANKAT_ASSETS = i.assets;
      PANKAT_WASM = i.wasm;
      PANKAT_DATABASE = documentsDir i;
      PANKAT_SUBDIR = i.subdir;
      PANKAT_SITE_URL = i.siteUrl;
      PANKAT_PORT = toString i.port;
      PANKAT_FLAT = lib.boolToString i.flat;
    } // gitEnv i;
    serviceConfig = {
      ExecStart = "${cfg.package}/bin/pankat";
      User = cfg.user;
      Group = cfg.group;
      WorkingDirectory = i.stateDir;
      EnvironmentFile = mkIf (i.environmentFile != null) i.environmentFile;
      Restart = "always";
      # pankat stops while the theme is missing (theme = "documents" before the first clone), without a pause
      # systemd would give up after 5 tries
      RestartSec = "5s";
      # new files group readable for nginx
      UMask = "0027";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ReadWritePaths = lib.unique [ i.stateDir i.input i.output ];
    };
  };

  gitService = name: i: {
    description = "Clone or pull the documents of the pankat blog ${name}";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs.git pkgs.openssh ];
    environment = gitEnv i;
    serviceConfig = {
      Type = "oneshot";
      User = cfg.user;
      Group = cfg.group;
      UMask = "0027";
    };
    # an existing checkout follows git.url and git.branch: a changed url or branch (also back to the default
    # branch, null) applies on the next run; the branch tracks origin, so the github webhook's git pull follows it
    script = ''
      input=${lib.escapeShellArg i.input}
      if [ ! -d "$input/.git" ]; then
        exec git clone ${lib.optionalString (i.git.branch != null) "--branch ${lib.escapeShellArg i.git.branch}"} \
          ${lib.escapeShellArg i.git.url} "$input"
      fi
      cd "$input"
      git remote set-url origin ${lib.escapeShellArg i.git.url}
      git fetch --prune origin
      ${if i.git.branch != null then "branch=${lib.escapeShellArg i.git.branch}" else ''
        git remote set-head origin --auto >/dev/null
        branch=$(git symbolic-ref --short refs/remotes/origin/HEAD)
        branch=''${branch#origin/}
      ''}
      if [ "$(git symbolic-ref --short -q HEAD)" != "$branch" ]; then
        echo "switching the checkout to the branch $branch"
        git checkout "$branch"
      fi
      git branch --set-upstream-to="origin/$branch" >/dev/null
      git merge --ff-only "origin/$branch"
    '';
  };

  locations = i:
    let
      s = i.subdir;
      proxy = {
        proxyPass = "http://127.0.0.1:${toString i.port}";
        recommendedProxySettings = true;
      };
      # nginx shows pankat's 404 page for the files it serves itself
      static = path: extra: {
        alias = "${path}/";
        extraConfig = ''
          error_page 404 ${s}/404.html;
          ${extra}
        '';
      };
      # the theme and the wasm are in the nix store, all files have the same mtime there: browsers have to
      # revalidate (the etag also has the size), or they'd keep an old css after an update
      fromStore = path: static path ''add_header Cache-Control "no-cache";'';
    in
    {
      "${s}/api/ws" = proxy // {
        proxyWebsockets = true;
        extraConfig = "proxy_read_timeout 86400;";
      };
      # longer prefixes than ^~ ${s}/ below, so they win
      "^~ ${s}/login" = proxy;
      "^~ ${s}/logout" = proxy;
      # /draft and /drafts/
      "^~ ${s}/draft" = proxy;
      "^~ ${s}/specialpages" = proxy;
      "= ${s}/api/session" = proxy;
      "= ${s}/github-webhook" = proxy;
      # the article sources (.mdwn, the 'article source' links) aren't in nginx's mime.types: text instead of
      # application/octet-stream (a download); the images next to them keep their types
      "^~ ${s}/posts/" = static "${i.input}/posts" ''default_type "text/plain; charset=utf-8";'';
      "^~ ${s}/media/" = static "${i.input}/media" "";
      "^~ ${s}/assets/" = if inStore i.assets then fromStore i.assets else static i.assets "";
      "^~ ${s}/wasm/" = fromStore i.wasm;
      "^~ ${s}/" = static i.output "";
      "= ${s}/".return = "301 ${s}/${i.nginx.landingPage}";
    } // optionalAttrs (s != "") {
      "= ${s}".return = "301 ${s}/${i.nginx.landingPage}";
    } // optionalAttrs i.nginx.redirectRoot {
      "= /".return = "301 ${s}/${i.nginx.landingPage}";
    };

  forInstances = f: mapAttrs' (name: i: f name i) instances;
  withGit = filterAttrs (_: i: i.git.url != null) instances;
  inStore = path: lib.hasPrefix "${builtins.storeDir}/" (toString path);
  # a theme which can change while pankat runs (theme = "documents"), see the restart below
  withMutableTheme = filterAttrs (_: i: !(inStore i.assets)) instances;
  ports = map (i: i.port) (attrValues instances);
in
{
  options.services.pankat = {
    instances = mkOption {
      type = types.attrsOf (types.submodule instance);
      default = { };
      description = "The pankat blogs, by name; each gets the service pankat-<name> and /nixcloud.webservices/<name>.";
    };

    package = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "pankat.packages.\${system}.default";
      description = "pankat with share/pankat/themes/<theme> and share/pankat/wasm.";
    };

    user = mkOption {
      type = types.str;
      default = "pankat";
      description = "User all instances run as, created when it's the default.";
    };

    group = mkOption {
      type = types.str;
      default = "pankat";
      description = "Group of the state directories, nginx is added to it to read the documents.";
    };
  };

  config = mkIf (instances != { }) (mkMerge [
    {
      assertions = [
        {
          assertion = lib.length ports == lib.length (lib.unique ports);
          message = "services.pankat.instances: every instance needs a port of its own.";
        }
      ] ++ lib.mapAttrsToList (name: i: {
        assertion = i.subdir == "" || (lib.hasPrefix "/" i.subdir && !lib.hasSuffix "/" i.subdir);
        message = ''services.pankat.instances."${name}".subdir must be "" or start with / and not end with /, like "/blog".'';
      }) instances;

      users.users = optionalAttrs (cfg.user == "pankat") {
        pankat = {
          isSystemUser = true;
          group = cfg.group;
          description = "pankat blog";
        };
      };
      users.groups = optionalAttrs (cfg.group == "pankat") { pankat = { }; };

      # group readable for nginx; pankat stops when input or output is missing
      systemd.tmpfiles.settings.pankat = lib.mkMerge (lib.mapAttrsToList (_: i:
        lib.genAttrs [ i.stateDir (documentsDir i) i.input i.output ] (_: {
          d = {
            user = cfg.user;
            group = cfg.group;
            mode = "0750";
          };
        })) instances);

      systemd.services = forInstances (name: i: nameValuePair "pankat-${name}" (service name i));
    }

    {
      systemd.services = mapAttrs' (name: i: nameValuePair "pankat-${name}-git" (gitService name i)) withGit;
      systemd.timers = mapAttrs' (name: i: nameValuePair "pankat-${name}-git" {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnUnitActiveSec = i.git.interval;
          OnBootSec = i.git.interval;
        };
      }) withGit;
    }

    {
      # pankat reads the templates and pandoc lua filters on startup: restart it when they change in a theme
      # outside of the nix store (a git pull by the timer or the github webhook, an edit); css and js are served
      # as they are
      systemd.paths = mapAttrs' (name: i: nameValuePair "pankat-${name}-theme" {
        wantedBy = [ "pankat-${name}.service" ];
        pathConfig = {
          PathChanged = [ "${i.assets}/templates" "${i.assets}/pandoc-lua" ];
          Unit = "pankat-${name}-theme.service";
        };
      }) withMutableTheme;
      systemd.services = mapAttrs' (name: i: nameValuePair "pankat-${name}-theme" {
        description = "Restart the pankat blog ${name} after a change of its theme";
        serviceConfig.Type = "oneshot";
        # a git pull changes several files: wait for the rest of them, one restart for all
        script = ''
          sleep 2
          systemctl try-restart pankat-${name}.service
        '';
      }) withMutableTheme;
    }

    (mkIf (lib.any (i: i.nginx.enable) (attrValues instances)) {
      services.nginx.enable = true;
      users.users.nginx.extraGroups = [ cfg.group ];
      services.nginx.virtualHosts = mkMerge (lib.mapAttrsToList (_: i: {
        ${i.nginx.virtualHost}.locations = locations i;
      }) (filterAttrs (_: i: i.nginx.enable) instances));
    })
  ]);
}
