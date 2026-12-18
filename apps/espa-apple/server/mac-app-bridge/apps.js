// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Fixed JXA entry point. Arguments are data, never evaluated as JavaScript.
function run(argv) {
  const input = JSON.parse(argv[0]);
  const a = input.arguments;
  if (input.app === 'DAPA' && input.operation === 'protocol_check') {
    return JSON.stringify({status:'protocol_ok', protocol:1, argument_length:a.probe.length});
  }
  const app = Application(input.app);
  function one(items, field, value) {
    const found = items.filter(x => x[field]() === value);
    if (found.length !== 1) throw new Error('Choose an exact account or list from the discovery tool.');
    return found[0];
  }
  if (input.operation === 'mail_accounts') {
    return JSON.stringify(app.accounts().filter(x => x.enabled()).map(x => ({name:x.name(), addresses:x.emailAddresses()})));
  }
  if (input.operation === 'mail_recent') {
    const accounts = app.accounts().filter(x => x.enabled() && x.emailAddresses().indexOf(a.address) >= 0);
    if (accounts.length !== 1) throw new Error('Choose one configured Mail account.');
    const inboxes = accounts[0].mailboxes().filter(x => /^(inbox|收件箱)$/i.test(x.name()));
    if (inboxes.length !== 1) throw new Error('Could not identify the selected account inbox.');
    const mailbox = inboxes[0];
    // On real macOS Mail with large IMAP inboxes (10k+ messages), JXA indexed access
    // `mailbox.messages[i]` is O(N) per property and times out. Use AppleScript range
    // `messages 1 thru 8` via NSAppleScript (2-3s total), keeping the JXA path for mocks.
    if (typeof ObjC !== 'undefined') {
      ObjC.import('Foundation');
      const accName = String(accounts[0].name()).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
      const mbName = String(mailbox.name()).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
      const script = [
        'tell application "Mail"',
        '  set mb to mailbox "' + mbName + '" of account "' + accName + '"',
        '  set totalCount to count of messages of mb',
        '  if totalCount is 0 then return ""',
        '  if totalCount > 8 then set totalCount to 8',
        '  set msgs to messages 1 thru totalCount of mb',
        '  set outLines to {}',
        '  set idx to 0',
        '  repeat with m in msgs',
        '    set idx to idx + 1',
        '    set s to ""',
        '    set subj to ""',
        '    set d to ""',
        '    set bodyText to ""',
        '    try',
        '      set s to sender of m as string',
        '    end try',
        '    try',
        '      set subj to subject of m as string',
        '    end try',
        '    try',
        '      set d to (date received of m) as «class isot» as string',
        '    end try',
        '    if idx <= 1 then',
        '      try',
        '        set rawBody to content of m as string',
        '        if (length of rawBody) > 600 then',
        '          set bodyText to text 1 thru 600 of rawBody',
        '        else',
        '          set bodyText to rawBody',
        '        end if',
        '      end try',
        '    end if',
        '    set end of outLines to s & (ASCII character 31) & subj & (ASCII character 31) & d & (ASCII character 31) & bodyText',
        '  end repeat',
        '  set AppleScript\'s text item delimiters to (ASCII character 30)',
        '  return outLines as string',
        'end tell',
      ].join('\n');
      const asObj = $.NSAppleScript.alloc.initWithSource(script);
      const errRef = Ref();
      const desc = asObj.executeAndReturnError(errRef);
      if (desc && desc.stringValue) {
        const raw = ObjC.unwrap(desc.stringValue);
        const messages = raw ? raw.split('\x1e').filter(Boolean).map(row => {
          const [sender = '', subject = '', received = '', excerpt = ''] = row.split('\x1f');
          return {
            sender: sender.slice(0, 320),
            subject: subject.slice(0, 400),
            received: received || new Date().toISOString(),
            excerpt: excerpt.replace(/\s+/g, ' ').trim().slice(0, 600),
          };
        }) : [];
        return JSON.stringify({ status: 'found', messages });
      }
    }
    const count = Math.min(mailbox.messages.length, 8);
    const rows = [];
    for (let index = 0; index < count; index++) {
      const message = mailbox.messages[index];
      const date = message.dateReceived();
      if (!(date instanceof Date)) continue;
      rows.push({
        time: date.getTime(),
        sender: String(message.sender() || '').slice(0, 320),
        subject: String(message.subject() || '').slice(0, 400),
        received: date.toISOString(),
        excerpt: String(message.content() || '').slice(0, 800),
      });
    }
    const messages = rows.sort((x, y) => y.time - x.time).map(({ sender, subject, received, excerpt }) => ({
      sender, subject, received, excerpt,
    }));
    return JSON.stringify({status:'found', messages});
  }
  if (input.operation === 'mail_send') {
    const addresses = app.accounts().filter(x => x.enabled()).flatMap(x => x.emailAddresses());
    if (addresses.indexOf(a.sender) < 0) throw new Error('Sender is not a configured Mail account.');
    const message = app.OutgoingMessage({subject:a.subject, content:a.body, sender:a.sender, visible:false});
    app.outgoingMessages.push(message);
    a.to.forEach(address => message.toRecipients.push(app.ToRecipient({address:address})));
    if (!app.send(message)) throw new Error('Mail did not accept the message for sending. Inspect Mail before retrying.');
    return JSON.stringify({status:'submitted', message:'Mail accepted this message for sending. Delivery is not confirmed.'});
  }
  if (input.operation === 'calendar_lists') {
    return JSON.stringify(app.calendars().map(x => ({id:x.calendarIdentifier(), name:x.name(), writable:x.writable()})));
  }
  if (input.operation === 'calendar_get') {
    const calendars = app.calendars.whose({calendarIdentifier:a.calendar_id})();
    if (calendars.length === 0) return JSON.stringify({status:'not_found', calendar_id:a.calendar_id, id:a.event_id});
    if (calendars.length !== 1) throw new Error('Calendar identifier is ambiguous.');
    const events = calendars[0].events.whose({uid:a.event_id})();
    if (events.length === 0) return JSON.stringify({status:'not_found', calendar_id:a.calendar_id, id:a.event_id});
    if (events.length !== 1) throw new Error('Event identifier is ambiguous.');
    const event = events[0];
    return JSON.stringify({status:'found', calendar_id:calendars[0].calendarIdentifier(), id:event.uid(), title:event.summary(), start:event.startDate().toISOString(), end:event.endDate().toISOString(), reminder_minutes:event.displayAlarms().map(alarm => { const interval = alarm.triggerInterval(); return typeof interval === 'number' && Number.isFinite(interval) ? -interval : null; })});
  }
  if (input.operation === 'calendar_create') {
    const calendar = one(app.calendars(), 'calendarIdentifier', a.calendar_id);
    if (!calendar.writable()) throw new Error('Calendar is read-only.');
    const event = app.Event({summary:a.title, startDate:new Date(a.start), endDate:new Date(a.end), description:a.notes || '', location:a.location || ''});
    calendar.events.push(event);
    if (a.reminder_minutes !== undefined) event.displayAlarms.push(app.DisplayAlarm({triggerInterval:-a.reminder_minutes}));
    return JSON.stringify({status:'created', calendar_id:a.calendar_id, id:event.uid(), title:event.summary(), start:event.startDate().toISOString(), end:event.endDate().toISOString()});
  }
  if (input.operation === 'reminder_lists') {
    return JSON.stringify(app.lists().map(x => ({id:x.id(), name:x.name()})));
  }
  if (input.operation === 'reminder_get') {
    const lists = app.lists.whose({id:a.list_id})();
    if (lists.length === 0) return JSON.stringify({status:'not_found', list_id:a.list_id, id:a.reminder_id});
    if (lists.length !== 1) throw new Error('Reminder list identifier is ambiguous.');
    const reminders = lists[0].reminders.whose({id:a.reminder_id})();
    if (reminders.length === 0) return JSON.stringify({status:'not_found', list_id:a.list_id, id:a.reminder_id});
    if (reminders.length !== 1) throw new Error('Reminder identifier is ambiguous.');
    const reminder = reminders[0];
    const due = reminder.dueDate();
    const alert = reminder.remindMeDate();
    return JSON.stringify({status:'found', list_id:lists[0].id(), id:reminder.id(), title:reminder.name(), due:due ? due.toISOString() : null, remind_at:alert ? alert.toISOString() : null, completed:reminder.completed()});
  }
  if (input.operation === 'reminder_create') {
    const list = one(app.lists(), 'id', a.list_id);
    const reminder = app.Reminder({name:a.title, body:a.notes || '', dueDate:new Date(a.due), remindMeDate:new Date(a.due)});
    list.reminders.push(reminder);
    return JSON.stringify({status:'created', list_id:a.list_id, id:reminder.id(), title:reminder.name(), due:reminder.dueDate().toISOString()});
  }
  throw new Error('Unsupported operation');
}
