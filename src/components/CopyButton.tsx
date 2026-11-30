import {useState} from 'react';
import styles from '../pages/index.module.css';

type CopyButtonProps = {
  text: string;
  label: string;
};

export default function CopyButton({text, label}: CopyButtonProps) {
  const [copied, setCopied] = useState(false);

  async function copy() {
    await navigator.clipboard.writeText(text);
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1800);
  }

  return (
    <button className={styles.copyButton} type="button" onClick={copy} aria-label={label}>
      {copied ? '已复制' : label}
    </button>
  );
}
