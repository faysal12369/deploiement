// What the pages of a target share: its header (name, state, address), its tabs, the operation running on it.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_state.dart';
import 'format.dart';
import 'i18n.dart';
import 'models.dart';
import 'motion.dart';
import 'operations.dart' show Level, LogLine;
import 'theme.dart';
import 'widgets.dart';

class TargetFrame extends StatelessWidget {
  const TargetFrame(this.app, this.project, this.target, {super.key, required this.section, this.actions = const [], this.children = const [], this.fill, this.controller});
  final AppState app;
  final Project project;
  final Target target;
  final String section;
  final List<Widget> actions, children;
  final Widget? fill;
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final t = target;
    final ty = Ty.of(context);
    final known = app.reports[t.id]?.status ?? app.statuses[t.id];
    final agent = (known?['agent'] as num?)?.toInt();
    final php = known?['php'] as String?;
    return PageFrame(
      kicker: project.name,
      onKicker: () => app.go('p:${project.id}'),
      title: t.name,
      controller: controller,
      top: app.busy ? const LinearProgressIndicator() : null,
      subtitle: MetaLine([
        StatusMark(app.health[t.id], withText: true),
        if (t.hasUrl)
          InkWell(onTap: t.open, child: Text(t.baseUrl, style: TextStyle(color: ty.p.accent)))
        else
          Text(tr('No address yet'), style: TextStyle(color: ty.p.changed)),
        if (t.environment.isNotEmpty) Text(Target.environmentLabel(t.environment)),
        Text(t.transport.label),
        if (php != null) Text('PHP $php'),
        if (agent != null) Text(tr('agent {v}', {'v': agent})),
        if (t.cloneOf.isNotEmpty) Text(tr('Clone of "{name}"', {'name': t.cloneOf})),
        if (t.lastAction.isNotEmpty) Text(t.lastAction),
      ]),
      actions: actions,
      tabs: PageTabs(
        [('', tr('Overview')), ('backups', tr('Backups')), ('files', tr('Files')), ('settings', tr('Settings'))],
        current: section,
        onTap: (id) => app.go(id.isEmpty ? 't:${t.id}' : 't:${t.id}:$id'),
      ),
      fill: fill,
      children: children,
    );
  }
}

/// The operation running, or why this page must wait; the last error of the target.
class TargetProgress extends StatelessWidget {
  const TargetProgress(this.app, this.target, {super.key});
  final AppState app;
  final Target target;

  @override
  Widget build(BuildContext context) {
    final p = Palette.of(context);
    if (app.busy && app.busyTarget == target.id) return WorkingPanel(app);
    if (app.busy) {
      return Notice(color: p.accent, icon: Icons.hourglass_top, title: tr('Working…'), text: tr('Another target is being worked on: wait for it to finish.'));
    }
    final err = app.errors[target.id];
    if (err == null) return const SizedBox();
    return Notice(
      color: p.removed,
      icon: Icons.error_outline,
      title: tr('Last action failed'),
      text: err,
      onClose: () {
        app.errors.remove(target.id);
        app.changed();
      },
    );
  }
}

/// The log of what was done.
class ActivityView extends StatelessWidget {
  const ActivityView(this.app, {super.key});
  final AppState app;

  @override
  Widget build(BuildContext context) {
    final log = app.journal;
    final ty = Ty.of(context);
    return ListenableBuilder(
      listenable: log,
      builder: (context, _) => Section(
        tr('Activity'),
        meta: log.lines.isEmpty ? tr('Nothing yet.') : log.lines.last.text,
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (app.activityOpen && log.lines.isNotEmpty) ...[
            SmallButton(tr('Copy'), onPressed: () {
              Clipboard.setData(ClipboardData(text: log.asText()));
              app.notify(tr('Log copied.'));
            }),
            SmallButton(tr('Clear'), onPressed: log.clear),
          ],
          SmallButton(app.activityOpen ? tr('Hide') : tr('Show'), onPressed: () {
            app.activityOpen = !app.activityOpen;
            app.changed();
          }),
        ]),
        child: !app.activityOpen
            ? null
            : Container(
                margin: const EdgeInsets.only(top: 12),
                height: 340,
                padding: const EdgeInsets.fromLTRB(14, 4, 8, 4),
                decoration: BoxDecoration(color: ty.p.sunken, borderRadius: BorderRadius.circular(8), border: Border.all(color: ty.p.rule)),
                child: log.lines.isEmpty
                    ? Padding(padding: const EdgeInsets.only(top: 8), child: Text(tr('Nothing yet.'), style: ty.mono(color: ty.p.faint)))
                    : ListView.builder(
                        reverse: true,
                        itemCount: log.lines.length,
                        itemBuilder: (_, i) => _line(context, log.lines[log.lines.length - 1 - i]),
                      ),
              ),
      ),
    );
  }

  Widget _line(BuildContext context, LogLine l) {
    final ty = Ty.of(context);
    final p = ty.p;
    final (String mark, Color color) = switch (l.level) {
      Level.step => ('▸', p.ink),
      Level.ok => ('✓', p.added),
      Level.warn => ('!', p.accent),
      Level.error => ('✗', p.removed),
      Level.info => ('·', p.muted),
      Level.detail => (' ', p.muted),
    };
    final time = '${hourMinute(l.time)}:${two(l.time.second)}';
    return Padding(
      padding: EdgeInsets.only(top: l.level == Level.step ? 8 : 0),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        SizedBox(width: 70, child: Text(time, style: ty.mono(size: 12, color: p.faint))),
        SizedBox(width: 18, child: Text(mark, style: ty.mono(size: 12, color: color, weight: FontWeight.w700))),
        Expanded(
          child: Text(l.level == Level.detail ? '  ${l.text}' : l.text,
              style: ty.mono(
                  size: 12,
                  color: l.level == Level.detail ? p.muted : (l.level == Level.error ? p.removed : p.ink),
                  weight: l.level == Level.step ? FontWeight.w700 : FontWeight.w400)),
        ),
      ]),
    );
  }
}

/// While an operation runs: the loader, what is being done (each step slides in), the steps already done, the time.
class WorkingPanel extends StatefulWidget {
  const WorkingPanel(this.app, {super.key});
  final AppState app;
  @override
  State<WorkingPanel> createState() => _WorkingPanelState();
}

class _WorkingPanelState extends State<WorkingPanel> {
  late final Timer tick = Timer.periodic(const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);

  @override
  void initState() {
    super.initState();
    tick; // starts the clock
  }

  @override
  void dispose() {
    tick.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final ty = Ty.of(context);
    final p = ty.p;
    final since = app.busySince ?? DateTime.now();
    final s = DateTime.now().difference(since).inSeconds;
    return Appear(
      child: AppCard(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
        child: ListenableBuilder(
          listenable: app.journal,
          builder: (context, _) {
            final lines = [for (final l in app.journal.lines) if (since.difference(l.time).inMilliseconds <= 500) l];
            final title = lines.where((l) => l.level == Level.step).map((l) => l.text).lastOrNull ?? tr('Working…');
            final now = app.journal.current ?? lines.where((l) => l.level != Level.detail).map((l) => l.text).lastOrNull ?? '';
            final done = lines.where((l) => l.level == Level.ok).toList();
            return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const DeployLoader(),
              const SizedBox(width: 16),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Flexible(child: Text(title, style: ty.cardTitle, maxLines: 2, overflow: TextOverflow.ellipsis)),
                    const SizedBox(width: 10),
                    const Dots(),
                  ]),
                  const SizedBox(height: 6),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 260),
                    layoutBuilder: (current, previous) => current ?? const SizedBox(), // the new step replaces the old one
                    transitionBuilder: (child, a) => FadeTransition(
                      opacity: a,
                      child: SlideTransition(position: Tween(begin: const Offset(0, .4), end: Offset.zero).animate(a), child: child),
                    ),
                    child: Text(now, key: ValueKey(app.journal.part == null ? now : ''), maxLines: 1, overflow: TextOverflow.ellipsis, style: ty.mono(size: 12.5, color: p.muted)),
                  ),
                  if (app.journal.part case final part?)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(value: part.clamp(0, 1).toDouble(), minHeight: 4, backgroundColor: p.rule),
                      ),
                    ),
                  if (done.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    for (final l in done.reversed.take(4).toList().reversed)
                      Appear(
                        key: ValueKey(l),
                        dy: 6,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Row(children: [
                            Icon(Icons.check_circle, size: 14, color: p.added),
                            const SizedBox(width: 8),
                            Expanded(child: Text(l.text, style: ty.small, maxLines: 1, overflow: TextOverflow.ellipsis)),
                          ]),
                        ),
                      ),
                  ],
                ]),
              ),
              const SizedBox(width: 12),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(s < 60 ? '$s s' : duration(s.toDouble()), style: ty.figure(size: 13, color: p.muted)),
                if (app.canStop) Padding(padding: const EdgeInsets.only(top: 8), child: OutlinedButton(key: const ValueKey('stop'), onPressed: app.stop, child: Text(tr('Stop')))),
              ]),
            ]);
          },
        ),
      ),
    );
  }
}
