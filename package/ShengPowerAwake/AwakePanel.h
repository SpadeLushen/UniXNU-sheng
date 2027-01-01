// SPDX-License-Identifier: MIT
#pragma once
#import <Cocoa/Cocoa.h>

static NSView *makeAwakePanel(NSTextField *summary,
                              NSTextField *acHeader,
                              NSArray<NSButton *> *acButtons,
                              NSTextField *acNote,
                              NSTextField *batteryHeader,
                              NSArray<NSButton *> *batteryButtons,
                              NSTextField *batteryNote,
                              NSButton *displayOff,
                              NSButton *quit) {
    const CGFloat width = 316.0;
    const CGFloat padX = 16.0;
    const CGFloat padTop = 14.0;
    const CGFloat padBottom = 14.0;
    const CGFloat contentW = width - padX * 2.0;

    const CGFloat summaryH = 20.0;
    const CGFloat afterSummary = 10.0;
    const CGFloat sepH = 1.0;
    const CGFloat afterSep = 10.0;
    const CGFloat headerH = 16.0;
    const CGFloat headerToRadios = 6.0;
    const CGFloat radioH = 19.0;
    const CGFloat radioGap = 5.0;
    const CGFloat radiosToNote = 6.0;
    const CGFloat noteIndent = 20.0;
    const CGFloat noteW = contentW - noteIndent;
    const CGFloat noteH = 34.0;
    const CGFloat noteToSep = 10.0;
    const CGFloat sepToFooter = 12.0;
    const CGFloat footerMinGap = 10.0;

    NSFont *summaryFont = [NSFont systemFontOfSize:NSFont.systemFontSize weight:NSFontWeightSemibold];
    NSFont *headerFont = [NSFont systemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightSemibold];
    NSFont *bodyFont = [NSFont systemFontOfSize:NSFont.systemFontSize weight:NSFontWeightRegular];
    NSFont *noteFont = [NSFont systemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightRegular];

    void (^styleSingleLine)(NSTextField *, NSFont *, NSColor *) = ^(NSTextField *label, NSFont *font, NSColor *color) {
        label.font = font;
        label.textColor = color;
        label.alignment = NSTextAlignmentLeft;
        label.usesSingleLineMode = YES;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.maximumNumberOfLines = 1;
    };

    void (^styleNote)(NSTextField *) = ^(NSTextField *note) {
        note.font = noteFont;
        note.textColor = NSColor.secondaryLabelColor;
        note.alignment = NSTextAlignmentLeft;
        note.usesSingleLineMode = NO;
        note.lineBreakMode = NSLineBreakByWordWrapping;
        note.maximumNumberOfLines = 2;
        note.cell.wraps = YES;
        note.cell.scrollable = NO;
        note.cell.truncatesLastVisibleLine = YES;
    };

    NSBox *(^makeSeparator)(CGFloat) = ^NSBox *(CGFloat yPos) {
        NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(padX, yPos, contentW, sepH)];
        sep.boxType = NSBoxSeparator;
        return sep;
    };

    NSView *(^makeRadioGroup)(NSArray<NSButton *> *, CGFloat, CGFloat) = ^NSView *(NSArray<NSButton *> *buttons, CGFloat yPos, CGFloat groupH) {
        NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(padX, yPos, contentW, groupH)];
        NSUInteger count = buttons.count;
        for (NSUInteger i = 0; i < count; ++i) {
            NSButton *btn = buttons[i];
            btn.controlSize = NSControlSizeRegular;
            btn.font = bodyFont;
            btn.lineBreakMode = NSLineBreakByTruncatingTail;
            CGFloat btnY = groupH - (CGFloat)(i + 1) * radioH - (CGFloat)i * radioGap;
            btn.frame = NSMakeRect(0.0, btnY, contentW, radioH);
            [container addSubview:btn];
        }
        return container;
    };

    styleSingleLine(summary, summaryFont, NSColor.labelColor);
    styleSingleLine(acHeader, headerFont, NSColor.secondaryLabelColor);
    styleSingleLine(batteryHeader, headerFont, NSColor.secondaryLabelColor);
    styleNote(acNote);
    styleNote(batteryNote);

    displayOff.controlSize = NSControlSizeRegular;
    displayOff.font = bodyFont;
    quit.controlSize = NSControlSizeRegular;
    quit.font = bodyFont;

    NSSize offSize = displayOff.fittingSize;
    NSSize quitSize = quit.fittingSize;
    CGFloat footerH = ceil(MAX(24.0, MAX(offSize.height, quitSize.height)));
    CGFloat offW = ceil(MAX(offSize.width, 96.0));
    CGFloat quitW = ceil(MAX(quitSize.width, 64.0));
    if (offW + footerMinGap + quitW > contentW) {
        CGFloat avail = contentW - footerMinGap;
        CGFloat total = offW + quitW;
        offW = floor(avail * (offW / total));
        quitW = avail - offW;
    }

    NSUInteger acCount = acButtons.count;
    CGFloat acGroupH = acCount > 0 ? ((CGFloat)acCount * radioH + (CGFloat)(acCount - 1) * radioGap) : 0.0;
    NSUInteger batCount = batteryButtons.count;
    CGFloat batGroupH = batCount > 0 ? ((CGFloat)batCount * radioH + (CGFloat)(batCount - 1) * radioGap) : 0.0;

    CGFloat totalHeight =
        padTop
        + summaryH + afterSummary
        + sepH + afterSep
        + headerH + headerToRadios + acGroupH + radiosToNote + noteH + noteToSep
        + sepH + afterSep
        + headerH + headerToRadios + batGroupH + radiosToNote + noteH + noteToSep
        + sepH + sepToFooter
        + footerH
        + padBottom;

    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, width, totalHeight)];
    CGFloat y = totalHeight - padTop;

    y -= summaryH;
    summary.frame = NSMakeRect(padX, y, contentW, summaryH);
    [root addSubview:summary];

    y -= afterSummary + sepH;
    [root addSubview:makeSeparator(y)];

    y -= afterSep + headerH;
    acHeader.frame = NSMakeRect(padX, y, contentW, headerH);
    [root addSubview:acHeader];

    y -= headerToRadios + acGroupH;
    [root addSubview:makeRadioGroup(acButtons, y, acGroupH)];

    y -= radiosToNote + noteH;
    acNote.frame = NSMakeRect(padX + noteIndent, y, noteW, noteH);
    [root addSubview:acNote];

    y -= noteToSep + sepH;
    [root addSubview:makeSeparator(y)];

    y -= afterSep + headerH;
    batteryHeader.frame = NSMakeRect(padX, y, contentW, headerH);
    [root addSubview:batteryHeader];

    y -= headerToRadios + batGroupH;
    [root addSubview:makeRadioGroup(batteryButtons, y, batGroupH)];

    y -= radiosToNote + noteH;
    batteryNote.frame = NSMakeRect(padX + noteIndent, y, noteW, noteH);
    [root addSubview:batteryNote];

    y -= noteToSep + sepH;
    [root addSubview:makeSeparator(y)];

    y -= sepToFooter + footerH;
    displayOff.frame = NSMakeRect(padX, y, offW, footerH);
    quit.frame = NSMakeRect(width - padX - quitW, y, quitW, footerH);
    [root addSubview:displayOff];
    [root addSubview:quit];

    return root;
}
