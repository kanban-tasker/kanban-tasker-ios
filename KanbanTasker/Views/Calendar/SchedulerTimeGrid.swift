import SwiftUI

/// The owner handles navigation and drafts. Tapping the background never writes data.
struct SchedulerTimeGrid: View {
  let entries: [SchedulerGridEntry]
  let mode: SchedulerMode
  let selectedDate: Date
  var dayCounts: [String: Int]? = nil
  var dayCountsAreStale = false
  var isComplete = true
  var openingID: Int? = nil
  var presentationScope = "local"
  var createDraft: ((Date) -> Void)? = nil
  let selectDay: (Date) -> Void
  let open: (Int) -> Void
  @Environment(\.calendar) private var calendar
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @ScaledMetric(relativeTo: .caption) private var hourHeight = 72.0
  @ScaledMetric(relativeTo: .caption) private var scaledBlockHeight = 44.0
  @ScaledMetric(relativeTo: .caption2) private var scaledRulerWidth = 44.0
  @ScaledMetric(relativeTo: .body) private var minimumMonthDayWidth = 44.0
  @State private var allDaySelection = SchedulerAllDaySelection()

  private var days: [Date] {
    SchedulerGridLayout.days(containing: selectedDate, mode: mode, calendar: calendar)
  }
  private var minimumBlockHeight: Double { max(44, scaledBlockHeight) }
  private var monthCellHeight: Double {
    dynamicTypeSize.isAccessibilitySize ? minimumBlockHeight + 48 : 82
  }

  var body: some View {
    GeometryReader { geometry in
      if mode == .month {
        monthGrid(width: geometry.size.width)
      } else {
        timeGrid(width: geometry.size.width, height: geometry.size.height)
      }
    }
    .sheet(
      item: Binding(
        get: { allDaySelection.day.map(DaySelection.init) }, set: { allDaySelection.day = $0?.date }),
      onDismiss: {
        if let id = allDaySelection.consume(in: entries, scope: presentationScope) { open(id) }
      }
    ) { selection in
      NavigationStack {
        List {
          Section {
            ForEach(allDayEntries(selection.date)) { entry in
              Button {
                allDaySelection.select(entry)
              } label: {
                HStack(alignment: .top, spacing: 12) {
                  Image(systemName: "calendar").foregroundStyle(Color.accentColor)
                  VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    if !entry.context.isEmpty {
                      Text(entry.context).font(.caption).foregroundStyle(.secondary)
                    }
                  }
                  Spacer(minLength: 0)
                  Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityHint("Closes this list and opens task details")
              .disabled(openingID != nil)
            }
          } header: {
            Text(dateLabel(selection.date, style: .init(date: .complete, time: .omitted)))
          } footer: {
            if !isComplete { Text("Showing loaded tasks. More entries may be available in the schedule.") }
          }
        }
        .navigationTitle("All-day tasks")
        .toolbar {
          ToolbarItem(placement: .confirmationAction) { Button("Done") { allDaySelection.cancel() } }
        }
      }
      #if os(macOS)
        .frame(minWidth: 360, idealWidth: 500, minHeight: 300, idealHeight: 500)
      #endif
    }
  }

  private struct DaySelection: Identifiable {
    let date: Date
    var id: Date { date }
  }

  private func dateLabel(_ date: Date, style: Date.FormatStyle) -> String {
    SchedulerEntryPresentation.dateLabel(date, style: style, calendar: calendar)
  }

  private func monthGrid(width: CGFloat) -> some View {
    let leading = SchedulerGridLayout.monthLeadingSpaces(selectedDate, calendar: calendar)
    let count = ((leading + days.count + 6) / 7) * 7
    let compact = width < 700 || dynamicTypeSize.isAccessibilitySize
    let usesDayList = SchedulerGridLayout.monthUsesDayList(width: width, minimumDayWidth: minimumMonthDayWidth)
    return ScrollView {
      VStack(spacing: 0) {
        if usesDayList {
          LazyVStack(spacing: 0) {
            ForEach(days, id: \.self) { day in monthDayRow(day) }
          }
        } else {
          HStack(spacing: 0) {
            ForEach(0..<7) { offset in
              Text(
                calendar.veryShortStandaloneWeekdaySymbols[(calendar.firstWeekday - 1 + offset) % 7]
              )
              .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 32)
              .accessibilityHidden(true)
            }
          }
          LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 1), count: 7),
            spacing: 1
          ) {
            ForEach(0..<count, id: \.self) { index in
              let dayIndex = index - leading
              if days.indices.contains(dayIndex) {
                monthCell(days[dayIndex], compact: compact)
              } else {
                Color.clear.frame(height: compact ? monthCellHeight : 140).accessibilityHidden(true)
              }
            }
          }
        }
        Text("Select a day to see its hourly schedule.")
          .font(.footnote).foregroundStyle(.secondary).padding()
        if dayCountsAreStale {
          Text("Day counts need a refresh after task deletion.")
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal).padding(.bottom)
        }
      }
    }
  }

  private func monthDayRow(_ day: Date) -> some View {
    let total = SchedulerGridLayout.monthCount(
      dayKey: CalendarPageQuery.dayKey(day, timeZone: calendar.timeZone),
      summary: dayCounts, loadedCount: entriesOnDay(day).count, isStale: dayCountsAreStale)
    return Button {
      selectDay(day)
    } label: {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text(dateLabel(day, style: .dateTime.weekday(.wide).month(.abbreviated).day()))
            .font(.body.weight(calendar.isDateInToday(day) ? .bold : .regular))
            .foregroundStyle(calendar.isDateInToday(day) ? Color.accentColor : .primary)
          Text(total.map { SchedulerEntryPresentation.countLabel($0) } ?? "Count needs refresh")
            .font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .padding(.horizontal, 16).padding(.vertical, 12)
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .background(calendar.isDate(day, inSameDayAs: selectedDate) ? Color.accentColor.opacity(0.1) : .clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("\(dateLabel(day, style: .init(date: .complete, time: .omitted))), \(total.map { SchedulerEntryPresentation.countLabel($0) } ?? "Count needs refresh")")
    .accessibilityValue(calendar.isDate(day, inSameDayAs: selectedDate) ? "Selected" : "")
    .accessibilityHint("Opens the day schedule")
    .accessibilityIdentifier("scheduler-month-day-\(CalendarPageQuery.dayKey(day, timeZone: calendar.timeZone))")
  }

  private func monthCell(_ day: Date, compact: Bool) -> some View {
    let items = entriesOnDay(day)
    let total = SchedulerGridLayout.monthCount(
      dayKey: CalendarPageQuery.dayKey(day, timeZone: calendar.timeZone),
      summary: dayCounts, loadedCount: items.count, isStale: dayCountsAreStale)
    return Button {
      selectDay(day)
    } label: {
      VStack(alignment: .leading, spacing: 5) {
        Text(dateLabel(day, style: .dateTime.day()))
          .font(.body.weight(calendar.isDateInToday(day) ? .bold : .regular))
          .foregroundStyle(calendar.isDateInToday(day) ? Color.accentColor : .primary)
        if let total, total > 0 {
          Text("\(total)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
          if !compact {
            ForEach(items.prefix(2)) { entry in
              Text(entry.title).font(.caption).lineLimit(1)
                .foregroundStyle(.primary)
            }
            if total > min(items.count, 2) {
              Text("+\(total - min(items.count, 2)) more").font(.caption2).foregroundStyle(
                .secondary)
            }
          }
        } else if dayCountsAreStale {
          Text("—").foregroundStyle(.secondary)
          if !compact {
            ForEach(items.prefix(2)) { entry in
              Text(entry.title).font(.caption).lineLimit(1).foregroundStyle(.primary)
            }
          }
        } else if !isComplete && dayCounts == nil {
          Text("…").foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(compact ? 5 : 10)
      .frame(
        maxWidth: .infinity, minHeight: compact ? monthCellHeight : 140,
        maxHeight: compact ? monthCellHeight : 140,
        alignment: .topLeading
      )
      .background(Color.ktSecondaryGroupedBackground)
      .overlay {
        if calendar.isDate(day, inSameDayAs: selectedDate) {
          Rectangle().stroke(Color.accentColor, lineWidth: 2)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      "\(dateLabel(day, style: .init(date: .complete, time: .omitted))), \(total.map { SchedulerEntryPresentation.countLabel($0) } ?? "Count needs refresh")"
    )
    .accessibilityHint("Opens the day schedule")
  }

  private func timeGrid(width: CGFloat, height: CGFloat) -> some View {
    let allDayPreviewLimit = SchedulerGridLayout.allDayPreviewLimit(
      width: width, height: height, rowHeight: minimumBlockHeight,
      accessibility: dynamicTypeSize.isAccessibilitySize)
    let layouts = days.map {
      SchedulerGridLayout.placements(
        entries: entries, day: $0, calendar: calendar,
        hourHeight: hourHeight, minimumHeight: minimumBlockHeight)
    }
    let rulerWidth: CGFloat = max(44, scaledRulerWidth)
    let baseWidth = max(
      dynamicTypeSize.isAccessibilitySize ? 280 : 190, width / CGFloat(max(1, days.count)))
    let widths = layouts.map {
      max(
        baseWidth,
        rulerWidth + CGFloat($0.map(\.laneCount).max() ?? 1)
          * (dynamicTypeSize.isAccessibilitySize ? 220 : 112))
    }
    let totalWidth = widths.reduce(0, +)
    let allDayRowHeight = max(44, minimumBlockHeight)
    let allDayHeight =
      CGFloat(min(allDayPreviewLimit, days.map { allDayEntries($0).count }.max() ?? 0))
      * (allDayRowHeight + 4)
      + (days.contains { allDayEntries($0).count > allDayPreviewLimit } ? 44 : 0)
    return ScrollViewReader { horizontal in
      ScrollView(.horizontal) {
        VStack(spacing: 0) {
          HStack(spacing: 0) {
            ForEach(Array(days.enumerated()), id: \.element) { index, day in
              Button {
                selectDay(day)
              } label: {
                Text(dateLabel(day, style: .dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                  .font(.subheadline.weight(.semibold))
                  .frame(
                    width: min(widths[index], width),
                    height: dynamicTypeSize.isAccessibilitySize ? 64 : 48
                  )
                  .frame(width: widths[index], alignment: .leading)
              }
              .buttonStyle(.plain)
              .foregroundStyle(calendar.isDateInToday(day) ? Color.accentColor : .primary)
              .id(day)
              .accessibilityHint("Opens the day schedule")
            }
          }
          if allDayHeight > 0 {
            HStack(alignment: .top, spacing: 0) {
              ForEach(Array(days.enumerated()), id: \.element) { index, day in
                VStack(spacing: 4) {
                  if allDayPreviewLimit > 0 {
                    Text(allDayEntries(day).isEmpty ? "All day" : "All day · \(allDayEntries(day).count)")
                      .font(.caption2).foregroundStyle(.secondary)
                      .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 5)
                  }
                  ForEach(allDayEntries(day).prefix(allDayPreviewLimit)) { entry in
                    entryButton(entry).frame(height: allDayRowHeight)
                  }
                  if allDayEntries(day).count > allDayPreviewLimit {
                    Button(allDayPreviewLimit == 0
                           ? "All day · \(allDayEntries(day).count)"
                           : "+\(allDayEntries(day).count - allDayPreviewLimit) more") {
                      allDaySelection.show(day, scope: presentationScope)
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Show all \(allDayEntries(day).count) all-day tasks for \(dateLabel(day, style: .init(date: .complete, time: .omitted)))")
                  }
                }.padding(.horizontal, 3)
                .frame(width: min(widths[index], width))
                .frame(
                  width: widths[index],
                  height: allDayHeight + (allDayPreviewLimit == 0 ? 0 : (dynamicTypeSize.isAccessibilitySize ? 40 : 20)),
                  alignment: .topLeading)
              }
            }
          }
          ScrollViewReader { vertical in
            ScrollView(.vertical) {
              HStack(alignment: .top, spacing: 0) {
                ForEach(Array(days.enumerated()), id: \.element) { index, day in
                  HStack(spacing: 0) {
                    VStack(spacing: 0) {
                      ForEach(0..<24) { hour in
                        Text(hourLabel(hour)).font(.caption2).lineLimit(1).foregroundStyle(
                          .secondary
                        )
                        .frame(width: rulerWidth, height: hourHeight, alignment: .top)
                        .id("hour-\(index)-\(hour)")
                        .accessibilityHidden(true)
                      }
                    }
                    dayColumn(day, placements: layouts[index], width: widths[index] - rulerWidth)
                  }
                }
              }
            }
            .onAppear { vertical.scrollTo("hour-0-8", anchor: .top) }
          }
        }
        .frame(width: totalWidth)
      }
      .onChange(of: selectedDate, initial: true) { _, _ in
        if mode == .week {
          horizontal.scrollTo(calendar.startOfDay(for: selectedDate), anchor: .leading)
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if totalWidth > width + 1 {
          Text(
            dynamicTypeSize.isAccessibilitySize
              ? "Scroll sideways for more."
              : (mode == .week
                ? "Scroll horizontally to see more days and tasks."
                : "Scroll horizontally to see overlapping tasks.")
          )
          .font(.caption2).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity).padding(.vertical, 4)
          .background(Color.ktGroupedBackground)
        }
      }
    }
  }

  private func dayColumn(_ day: Date, placements: [SchedulerGridLayout.Placement], width: CGFloat)
    -> some View
  {
    ZStack(alignment: .topLeading) {
      VStack(spacing: 0) {
        ForEach(0..<24) { _ in
          Rectangle().fill(.separator.opacity(0.35)).frame(height: 0.5)
            .frame(height: hourHeight, alignment: .top)
        }
      }
      .contentShape(Rectangle())
      .onTapGesture { location in
        guard let createDraft, let start = SchedulerGridLayout.draftStart(
          day: day, y: location.y, hourHeight: hourHeight, calendar: calendar
        ) else { return }
        createDraft(start)
      }
      .accessibilityHidden(true)
      ForEach(placements) { placement in
        let laneWidth = width / CGFloat(placement.laneCount)
        entryButton(placement.entry)
          .frame(width: laneWidth - 6, height: placement.height, alignment: .topLeading)
          .clipped()
          .offset(x: CGFloat(placement.lane) * laneWidth + 3, y: placement.top)
      }
      TimelineView(.periodic(from: .now, by: 60)) { context in
        if calendar.isDate(context.date, inSameDayAs: day) {
          Rectangle().fill(.red).frame(height: 1)
            .offset(
              y: SchedulerGridLayout.minuteOfDay(context.date, calendar: calendar) * hourHeight / 60
            )
            .accessibilityHidden(true).allowsHitTesting(false)
        }
      }
    }
    .frame(width: width, height: hourHeight * 24, alignment: .topLeading)
    .background(Color.ktSecondaryGroupedBackground)
    .overlay(alignment: .leading) {
      Rectangle().fill(.separator.opacity(0.35)).frame(width: 0.5).allowsHitTesting(false)
    }
  }

  private func entryButton(_ entry: SchedulerGridEntry) -> some View {
    Button {
      open(entry.id)
    } label: {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 3) {
          if entry.isDeadline { Image(systemName: "flag").font(.caption2) }
          Text(entry.title).font(.caption.weight(.semibold)).lineLimit(2)
          if openingID == entry.id { ProgressView().controlSize(.mini) }
        }
        if !entry.isAllDay {
          ViewThatFits(in: .horizontal) {
            Text(compactTimeLabel(entry)).fixedSize(horizontal: true, vertical: false)
            Text(compactTimeLabel(entry, startOnly: true)).fixedSize(
              horizontal: true, vertical: false)
          }.font(.caption2).lineLimit(1).foregroundStyle(.secondary)
        }
      }
      .padding(5)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .frame(minHeight: 44)
      .background(
        entry.priority == .none
          ? Color.accentColor.opacity(0.13) : entry.priority.color.opacity(0.13),
        in: RoundedRectangle(cornerRadius: 5)
      )
      .overlay(alignment: .leading) {
        RoundedRectangle(cornerRadius: 2).fill(
          entry.priority == .none ? Color.accentColor : entry.priority.color
        ).frame(width: 3)
      }
      .contentShape(Rectangle())
    }
    .foregroundStyle(.primary).buttonStyle(.plain).disabled(openingID != nil)
    .accessibilityLabel(
      "\(entry.title), \(entry.isAllDay ? "All day" : timeLabel(entry)), \(entry.context)"
    )
    .accessibilityValue(openingID == entry.id ? "Opening task" : "")
    .accessibilityHint("Opens task details")
    .help("\(entry.title)\n\(entry.context)\n\(entry.isAllDay ? "All day" : timeLabel(entry))")
  }

  private func compactTimeLabel(_ entry: SchedulerGridEntry, startOnly: Bool = false) -> String {
    var style = Date.FormatStyle.dateTime.hour().minute()
    style.timeZone = calendar.timeZone
    let time = entry.start.formatted(style)
    if entry.isDeadline { return "Due \(time)" }
    if startOnly || entry.end <= entry.start { return time }
    return "\(time) – \(entry.end.formatted(style))"
  }

  private func timeLabel(_ entry: SchedulerGridEntry) -> String {
    var style = Date.FormatStyle.dateTime.hour().minute().timeZone(.specificName(.short))
    style.timeZone = calendar.timeZone
    let time = entry.start.formatted(style)
    if entry.isDeadline { return "Due \(time)" }
    if entry.end <= entry.start { return time }
    return
      "\(time) – \(entry.end.formatted(style))"
  }

  private func hourLabel(_ hour: Int) -> String {
    // A stable non-transition day supplies locale-aware wall-clock labels.
    let reference =
      calendar.date(from: DateComponents(year: 2027, month: 1, day: 15, hour: hour)) ?? selectedDate
    var style = Date.FormatStyle.dateTime.hour()
    style.timeZone = calendar.timeZone
    return reference.formatted(style)
  }

  private func entriesOnDay(_ day: Date) -> [SchedulerGridEntry] {
    guard let interval = calendar.dateInterval(of: .day, for: day) else { return [] }
    return entries.filter { $0.intersects(interval) }.sorted {
      $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start
    }
  }

  private func allDayEntries(_ day: Date) -> [SchedulerGridEntry] {
    entriesOnDay(day).filter(\.isAllDay)
  }
}
