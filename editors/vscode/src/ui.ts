// A tree of `Node`s, and a page beside the code.
import { randomBytes } from 'node:crypto';
import * as vscode from 'vscode';
import type { Node } from './nodes';
import { page } from './pages';
import { open } from './tuck';

export class Tree implements vscode.TreeDataProvider<Node> {
  private changed = new vscode.EventEmitter<void>();
  readonly onDidChangeTreeData = this.changed.event;
  roots: Node[] = [];
  readonly view: vscode.TreeView<Node>;

  constructor(context: vscode.ExtensionContext, id: string) {
    this.view = vscode.window.createTreeView(id, { treeDataProvider: this, showCollapseAll: true });
    context.subscriptions.push(this.view, this.changed);
  }
  show(roots: Node[], note?: string): void {
    this.roots = roots;
    this.view.description = note;
    this.changed.fire();
  }
  getChildren(n?: Node): Node[] { return n ? n.children ?? [] : this.roots; }
  getTreeItem(n: Node): vscode.TreeItem {
    const item = new vscode.TreeItem(n.label, n.children?.length
      ? this.roots.includes(n) ? vscode.TreeItemCollapsibleState.Expanded : vscode.TreeItemCollapsibleState.Collapsed
      : vscode.TreeItemCollapsibleState.None);
    item.description = n.note;
    item.tooltip = n.tip ?? [n.label, n.note].filter(Boolean).join('  ');
    item.contextValue = n.context;
    if (n.icon) item.iconPath = new vscode.ThemeIcon(n.icon, n.colour ? new vscode.ThemeColor(n.colour) : undefined);
    if (n.at) item.command = { command: 'tuck.open', title: 'Open', arguments: [n.at] };
    return item;
  }
}

const panels = new Map<string, vscode.WebviewPanel>();

/** Show `body` in the page called `id`, made when it is not open. */
export function showPage(id: string, title: string, body: string): void {
  let p = panels.get(id);
  if (!p) {
    p = vscode.window.createWebviewPanel(`tuck.${id}`, title, { viewColumn: vscode.ViewColumn.Beside, preserveFocus: true }, { enableScripts: true, localResourceRoots: [], enableFindWidget: true });
    p.onDidDispose(() => panels.delete(id));
    p.webview.onDidReceiveMessage(async (m: { path?: string; line?: number; copy?: string }) => {
      if (m.copy) {
        await vscode.env.clipboard.writeText(m.copy);
        vscode.window.setStatusBarMessage('Copied', 2000);
      } else if (m.path && m.line) await open({ path: m.path, line: m.line }, true);
    });
    panels.set(id, p);
  }
  p.title = title;
  p.webview.html = page(title, body, randomBytes(16).toString('hex'));
}
export const isShown = (id: string) => panels.has(id);
