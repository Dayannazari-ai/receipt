import 'package:flutter/material.dart';

/// پیشوند احترامی نام مشتری. فقط هنگام ثبت مشتری جدید استفاده می‌شود و
/// جزو خود نام ذخیره می‌شود (بدون تغییر دیتابیس). رشته‌ی خالی = بدون پیشوند.
const String defaultHonorific = 'آقای';
const List<String> honorifics = ['آقای', 'خانم', ''];

String withHonorific(String honorific, String name) {
  final n = name.trim();
  if (honorific.isEmpty || n.isEmpty) return n;
  final first = n.replaceAll('ي', 'ی').split(RegExp(r'\s+')).first;
  const known = {'آقای', 'اقای', 'آقا', 'خانم', 'خانوم', 'سرکار', 'جناب'};
  if (known.contains(first)) return n;
  return '$honorific $n';
}

/// کادر کوچک انتخاب پیشوند.
class HonorificPicker extends StatelessWidget {
  final String value;
  final ValueChanged<String> onChanged;
  const HonorificPicker({super.key, required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).colorScheme.primary),
        borderRadius: BorderRadius.circular(12),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: value,
          isDense: false,
          items: honorifics
              .map((h) => DropdownMenuItem<String>(value: h, child: Text(h.isEmpty ? 'بدون' : h)))
              .toList(),
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }
}
