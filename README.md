# tissues

A terminal UI for GitLab, GitHub and Jira issues.

Find issues, keep the views you use, and change status, milestone,
assignees and labels without going to the browser, one issue at a time or
several at once.

## Features

- Views in a sidebar: saved views from GitLab and Jira, and local ones
- One filter syntax for every tracker: `label:bug -label:wontfix assignee:me milestone:v2.0 crash`
- Go to an issue by number (`g`, or `#2037` in the filter)
- Sort by any column, choose and reorder the columns, group the list and fold the groups
- A reading pane below or beside the list, or full screen
- Change status, milestone, assignees and labels, close, reopen and comment
- Select several issues with Space and change them all at once
- Star issues to keep them at hand
- Label colours from the tracker
- Open a view or an issue in the browser
- Mouse: wheel scrolling, clicks, double clicks, click a column name to sort
- Opens at once from a cache while the list refreshes in the background

## Install

Requires Perl 5.14+ and the Curses and Term::ReadKey modules.

```sh
curl -fsSL https://raw.githubusercontent.com/nicomen/tissues/main/install.sh | sh
```

The script installs one self-contained `tissues` file. Curses and
Term::ReadKey are compiled modules, so they come from your system instead;
the installer tells you if they are missing:

```sh
sudo apt install libcurses-perl libterm-readkey-perl   # Debian/Ubuntu
sudo dnf install perl-Curses perl-TermReadKey          # Fedora/RHEL
```

Or install everything from CPAN:

```sh
cpanm App::Tissues
```

## Use

```sh
tissues
```

The first run writes `~/.config/tissues/config.yaml`. Add your trackers
there:

```yaml
trackers:
  - name: work
    type: gitlab
    host: gitlab.example.com
    project: group/project      # or a group, for all of its projects
  - name: github
    type: github
    project: owner/repo         # or an owner, for all of their repositories
  - name: jira
    type: jira
    url: https://example.atlassian.net
    email: you@example.com      # leave out for a Server/Data Center token
    token_env: JIRA_API_TOKEN   # or token: ...
    project: ABC
```

Signing in:

- GitLab: `GITLAB_TOKEN`, or the token `glab auth login` keeps
- GitHub: `gh auth login`
- Jira: an API token, from `token` or the variable named in `token_env`

A view keeps its filter, sort, grouping and columns. Press `n` for a new
one, pick what you want in the form, and choose "Save as a view".

Merge requests, pull requests, pipelines and workflow runs are lists too:
pick their type in the filter form (`/`), or open "To review" and "My merge
requests" under My work. Enter on a pipeline shows its jobs, and Enter on a
job shows its log, following it while the job runs.

The Inbox under My work lists what waits for you: the GitLab to-do list,
GitHub notifications, or Jira issues you follow that changed this week.
tissues checks it every 5 minutes and shows new entries as desktop
notifications. The reading pane shows what happened to an item between its
comments, and `L` lists the messages tissues showed.

Press `?` in the app for all keys. `perldoc tissues` has the rest.

## Keys

| Key | |
|---|---|
| `Enter` | open the view or issue; on a group heading, fold it |
| `/` `n` | change the filter, sort and grouping; start a new view |
| `g` | go to an issue by number |
| `S` `C` `G` `z` | sort, columns, group, fold all groups |
| `K` | compact list: the first letters of status, assignees and labels |
| `T` | subtasks under their parents; `Right` and `Left` open and fold them |
| `L` | what happened: the messages tissues showed, with their times |
| `d` `D` | in the Inbox: mark an entry done, or all of them |
| `[` `]` | make the views, list or reading pane smaller or larger; or drag the lines between them |
| `F4` or `V`, `P` | show or hide the views; reading pane off, below or beside |
| `Space` `A` `Esc` | select an issue, select all, select none |
| `s` `m` `a` `l` | status, milestone, assignees, labels |
| `c` `x` `o` `*` | comment, close or reopen, open in browser, star |
| `M` | merge request actions: approve, merge, draft or ready, reviewers |
| drag, `y` | in the reading pane or the log: select text with the mouse and copy it; `y` copies the selection, or all the text |
| `J` `w` | a pipeline's jobs and their logs; watch a pipeline and beep when it ends |
| `v` `d` | save as a view, delete a view |
| `r` | refresh |
| `q` | quit |

## License

Artistic License 2.0.
